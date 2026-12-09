#include "AudioLookaheadBridge.h"
#include <errno.h>
#include <math.h>
#include <stdio.h>

@import Libavutil;
@import Libavcodec;
@import Libavformat;
@import Libswresample;

static const int VAAudioRate = 16000;

BOOL VAStartDubbingOutput(AVAudioEngine *engine, AVAudioPlayerNode *node, AVAudioFormat *format) {
    @try {
        [engine attachNode:node];
        [engine connect:node to:engine.mainMixerNode format:format];
        [engine prepare];
        return [engine startAndReturnError:NULL];
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

BOOL VAScheduleDubbingAudio(AVAudioEngine *engine, AVAudioPlayerNode *node,
                            AVAudioPCMBuffer *buffer, void (^completion)(void)) {
    @try {
        if (![engine isRunning]) return NO;
        [node scheduleBuffer:buffer completionCallbackType:AVAudioPlayerNodeCompletionDataPlayedBack
           completionHandler:^(__unused AVAudioPlayerNodeCompletionCallbackType type) { completion(); }];
        if (![node isPlaying]) {
            if (![engine isRunning]) return NO;
            [node play];
        }
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

struct VAAudioLookahead {
    void *opaque;
    VAAudioCacheRead read;
    VAAudioCacheLength length;
    VAAudioCacheCancelled cancelled;
    int64_t byteOffset;
    AVIOContext *io;
    AVFormatContext *format;
    AVCodecContext *codec;
    AVPacket *packet;
    AVFrame *frame;
    SwrContext *resampler;
    AVChannelLayout inputLayout;
    int inputRate;
    enum AVSampleFormat inputFormat;
    uint8_t *pcm;
    unsigned int pcmCapacity;
    int streamIndex;
    AVRational timeBase;
    double origin;
    double startTime;
    double nextTime;
    double previousInputEnd;
    int hasTime;
    int packetPending;
    int sentEOF;
};

static int VAIsCancelled(void *opaque) {
    VAAudioLookahead *decoder = opaque;
    return decoder->cancelled(decoder->opaque);
}

static int VAReadBytes(void *opaque, uint8_t *bytes, int length) {
    VAAudioLookahead *decoder = opaque;
    if (VAIsCancelled(decoder)) return AVERROR_EXIT;
    int count = decoder->read(decoder->opaque, decoder->byteOffset, bytes, length);
    if (count == 0) return AVERROR_EOF;
    if (count == -1) return AVERROR_EXIT;
    if (count < 0 || count > length || decoder->byteOffset > INT64_MAX - count) return AVERROR(EIO);
    decoder->byteOffset += count;
    return count;
}

static int64_t VASeekBytes(void *opaque, int64_t offset, int flags) {
    VAAudioLookahead *decoder = opaque;
    if (VAIsCancelled(decoder)) return AVERROR_EXIT;
    int64_t size = decoder->length(decoder->opaque);
    if (flags & AVSEEK_SIZE) return size >= 0 ? size : AVERROR(ENOSYS);
    int64_t base = 0;
    switch (flags & ~AVSEEK_FORCE) {
        case SEEK_SET: break;
        case SEEK_CUR: base = decoder->byteOffset; break;
        case SEEK_END:
            if (size < 0) return AVERROR(ENOSYS);
            base = size;
            break;
        default: return AVERROR(EINVAL);
    }
    int64_t position;
    if (__builtin_add_overflow(base, offset, &position) || position < 0 || (size >= 0 && position > size)) {
        return AVERROR(EINVAL);
    }
    decoder->byteOffset = position;
    return position;
}

static int VARejectNestedIO(AVFormatContext *format, AVIOContext **io, const char *url, int flags, AVDictionary **options) {
    // The primary custom AVIO is supplied directly. Demuxers must never open nested files or network URLs.
    return AVERROR(EACCES);
}

void VAAudioLookaheadClose(VAAudioLookahead *decoder) {
    if (!decoder) return;
    av_packet_free(&decoder->packet);
    av_frame_free(&decoder->frame);
    swr_free(&decoder->resampler);
    av_channel_layout_uninit(&decoder->inputLayout);
    avcodec_free_context(&decoder->codec);
    avformat_close_input(&decoder->format);
    if (decoder->io) {
        av_freep(&decoder->io->buffer);
        avio_context_free(&decoder->io);
    }
    av_freep(&decoder->pcm);
    av_free(decoder);
}

static double VAMediaOrigin(AVFormatContext *format) {
    if (format->start_time != AV_NOPTS_VALUE) return (double)format->start_time / AV_TIME_BASE;
    double origin = INFINITY;
    for (unsigned int index = 0; index < format->nb_streams; index++) {
        AVStream *stream = format->streams[index];
        if (stream->codecpar->codec_type != AVMEDIA_TYPE_AUDIO && stream->codecpar->codec_type != AVMEDIA_TYPE_VIDEO) continue;
        if (stream->start_time != AV_NOPTS_VALUE && stream->time_base.num > 0 && stream->time_base.den > 0) {
            origin = fmin(origin, stream->start_time * av_q2d(stream->time_base));
        }
    }
    return isfinite(origin) ? origin : 0;
}

VAAudioLookahead *VAAudioLookaheadOpen(void *opaque, VAAudioCacheRead read, VAAudioCacheLength length,
                                      VAAudioCacheCancelled cancelled, int32_t streamIndex, double startTime, int32_t *error) {
    int status = AVERROR(ENOMEM);
    AVDictionary *options = NULL;
    VAAudioLookahead *decoder = av_mallocz(sizeof(*decoder));
    if (!decoder) { *error = status; return NULL; }
    decoder->opaque = opaque;
    decoder->read = read;
    decoder->length = length;
    decoder->cancelled = cancelled;
    decoder->startTime = startTime;
    decoder->previousInputEnd = NAN;
    decoder->format = avformat_alloc_context();
    if (!decoder->format) goto failed;
    unsigned char *buffer = av_malloc(65536);
    if (!buffer) goto failed;
    decoder->io = avio_alloc_context(buffer, 65536, 0, decoder, VAReadBytes, NULL, VASeekBytes);
    if (!decoder->io) { av_free(buffer); goto failed; }
    decoder->format->pb = decoder->io;
    decoder->format->flags |= AVFMT_FLAG_CUSTOM_IO;
    decoder->format->interrupt_callback = (AVIOInterruptCB){ .callback = VAIsCancelled, .opaque = decoder };
    decoder->format->io_open = VARejectNestedIO;
    status = av_dict_set(&options, "format_whitelist", "mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,mpeg,mpegts,avi,flv,asf,ogg,aac,mp3,wav,flac", 0);
    if (status < 0) goto failed;
    status = av_dict_set(&options, "probesize", "1048576", 0);
    if (status < 0) goto failed;
    status = avformat_open_input(&decoder->format, NULL, NULL, &options);
    av_dict_free(&options);
    if (status < 0) goto failed;

    // Probe only the selected audio stream so video cannot consume the lookahead window.
    if (streamIndex < 0) streamIndex = av_find_best_stream(decoder->format, AVMEDIA_TYPE_AUDIO, -1, -1, NULL, 0);
    status = AVERROR_STREAM_NOT_FOUND;
    if (streamIndex < 0 || (unsigned int)streamIndex >= decoder->format->nb_streams) goto failed;
    AVStream *stream = decoder->format->streams[streamIndex];
    if (stream->codecpar->codec_type != AVMEDIA_TYPE_AUDIO) goto failed;
    for (unsigned int index = 0; index < decoder->format->nb_streams; index++) {
        if (index != (unsigned int)streamIndex) decoder->format->streams[index]->discard = AVDISCARD_ALL;
    }
    decoder->format->probesize = 262144;
    decoder->format->max_analyze_duration = AV_TIME_BASE / 2;
    status = avformat_find_stream_info(decoder->format, NULL);
    if (status < 0) goto failed;
    status = AVERROR_INVALIDDATA;
    if (stream->time_base.num <= 0 || stream->time_base.den <= 0) goto failed;
    decoder->streamIndex = streamIndex;
    decoder->timeBase = stream->time_base;
    decoder->origin = VAMediaOrigin(decoder->format);

    const AVCodec *codec = avcodec_find_decoder(stream->codecpar->codec_id);
    status = AVERROR_DECODER_NOT_FOUND;
    if (!codec) goto failed;
    status = AVERROR(ENOMEM);
    decoder->codec = avcodec_alloc_context3(codec);
    decoder->packet = av_packet_alloc();
    decoder->frame = av_frame_alloc();
    if (!decoder->codec || !decoder->packet || !decoder->frame) goto failed;
    status = avcodec_parameters_to_context(decoder->codec, stream->codecpar);
    if (status < 0) goto failed;
    decoder->codec->pkt_timebase = stream->time_base;
    decoder->codec->thread_count = 1;
    status = avcodec_open2(decoder->codec, codec, NULL);
    if (status < 0) goto failed;

    if (startTime > 0) {
        double absolute = (startTime + decoder->origin) * AV_TIME_BASE;
        status = AVERROR(EINVAL);
        if (!isfinite(absolute) || absolute <= (double)INT64_MIN || absolute >= (double)INT64_MAX) goto failed;
        int64_t targetUS = (int64_t)llround(absolute);
        // Matroska cues commonly index video only. Re-enable video for the global seek.
        for (unsigned int index = 0; index < decoder->format->nb_streams; index++) {
            AVStream *candidate = decoder->format->streams[index];
            if (candidate->codecpar->codec_type == AVMEDIA_TYPE_VIDEO) candidate->discard = AVDISCARD_DEFAULT;
        }
        status = avformat_seek_file(decoder->format, -1, INT64_MIN, targetUS, targetUS, 0);
        if (status < 0) {
            int64_t target = av_rescale_q(targetUS, AV_TIME_BASE_Q, stream->time_base);
            status = av_seek_frame(decoder->format, streamIndex, target, AVSEEK_FLAG_BACKWARD);
        }
        if (status < 0) goto failed;
        for (unsigned int index = 0; index < decoder->format->nb_streams; index++) {
            if (index != (unsigned int)streamIndex) decoder->format->streams[index]->discard = AVDISCARD_ALL;
        }
        avcodec_flush_buffers(decoder->codec);
    }
    *error = 0;
    return decoder;

failed:
    av_dict_free(&options);
    VAAudioLookaheadClose(decoder);
    *error = status;
    return NULL;
}

static int VAConfigureResampler(VAAudioLookahead *decoder, AVFrame *frame, int *changed) {
    AVChannelLayout fallback = {0};
    AVChannelLayout *input = &frame->ch_layout;
    if (input->nb_channels <= 0 || input->nb_channels > 64 || frame->sample_rate <= 0 || frame->nb_samples < 0) return AVERROR_INVALIDDATA;
    if (input->order == AV_CHANNEL_ORDER_UNSPEC) {
        av_channel_layout_default(&fallback, input->nb_channels);
        input = &fallback;
    }
    *changed = !decoder->resampler || decoder->inputRate != frame->sample_rate || decoder->inputFormat != frame->format
        || av_channel_layout_compare(&decoder->inputLayout, input) != 0;
    int status = 0;
    if (*changed) {
        AVChannelLayout output = AV_CHANNEL_LAYOUT_MONO;
        swr_free(&decoder->resampler);
        av_channel_layout_uninit(&decoder->inputLayout);
        status = av_channel_layout_copy(&decoder->inputLayout, input);
        if (status >= 0) {
            status = swr_alloc_set_opts2(&decoder->resampler, &output, AV_SAMPLE_FMT_S16, VAAudioRate,
                                         input, frame->format, frame->sample_rate, 0, NULL);
        }
        if (status >= 0) status = swr_init(decoder->resampler);
        if (status >= 0) {
            decoder->inputRate = frame->sample_rate;
            decoder->inputFormat = frame->format;
        }
    }
    av_channel_layout_uninit(&fallback);
    return status;
}

static int VACopyPCM(VAAudioLookahead *decoder, AVFrame *frame, const uint8_t **bytes, double *startPTS) {
    int inputSamples = frame ? frame->nb_samples : 0;
    int capacity = swr_get_out_samples(decoder->resampler, inputSamples);
    if (capacity < 0) return capacity;
    if (capacity > VAAudioRate * 10) return AVERROR_INVALIDDATA;
    if (capacity == 0) return 0;
    av_fast_malloc(&decoder->pcm, &decoder->pcmCapacity, capacity * 2);
    if (!decoder->pcm) return AVERROR(ENOMEM);
    uint8_t *output[] = { decoder->pcm };
    const uint8_t **input = frame ? (const uint8_t **)frame->extended_data : NULL;
    int samples = swr_convert(decoder->resampler, output, capacity, input, inputSamples);
    if (samples <= 0) return samples;
    *startPTS = decoder->nextTime;
    *bytes = decoder->pcm;
    decoder->nextTime += (double)samples / VAAudioRate;
    return samples * 2;
}

static int VAReadFramePCM(VAAudioLookahead *decoder, const uint8_t **bytes, double *startPTS) {
    AVFrame *frame = decoder->frame;
    int changed = 0;
    int status = VAConfigureResampler(decoder, frame, &changed);
    if (status < 0) return status;
    int64_t timestamp = frame->best_effort_timestamp == AV_NOPTS_VALUE ? frame->pts : frame->best_effort_timestamp;
    double time = timestamp == AV_NOPTS_VALUE
        ? (isfinite(decoder->previousInputEnd) ? decoder->previousInputEnd : decoder->startTime)
        : timestamp * av_q2d(decoder->timeBase) - decoder->origin;
    if (!isfinite(time)) return AVERROR_INVALIDDATA;
    int discontinuity = (isfinite(decoder->previousInputEnd) && fabs(time - decoder->previousInputEnd) > 0.02)
        || (decoder->hasTime && fabs(time - decoder->nextTime) > 0.05);
    if (discontinuity && !changed) {
        swr_close(decoder->resampler);
        status = swr_init(decoder->resampler);
        if (status < 0) return status;
    }
    if (!decoder->hasTime || changed || discontinuity) {
        decoder->nextTime = time;
        decoder->hasTime = 1;
    }
    decoder->previousInputEnd = time + (double)frame->nb_samples / frame->sample_rate;
    return VACopyPCM(decoder, frame, bytes, startPTS);
}

int32_t VAAudioLookaheadRead(VAAudioLookahead *decoder, const uint8_t **bytes, double *startPTS) {
    *bytes = NULL;
    *startPTS = 0;
    while (!VAIsCancelled(decoder)) {
        int status = avcodec_receive_frame(decoder->codec, decoder->frame);
        if (status >= 0) {
            int output = VAReadFramePCM(decoder, bytes, startPTS);
            av_frame_unref(decoder->frame);
            if (output != 0) return output;
        } else if (status == AVERROR_EOF) {
            return decoder->resampler ? VACopyPCM(decoder, NULL, bytes, startPTS) : 0;
        } else if (status != AVERROR(EAGAIN)) {
            return status;
        } else {
            if (decoder->sentEOF) return AVERROR_INVALIDDATA;
            if (!decoder->packetPending) {
                while (!VAIsCancelled(decoder)) {
                    status = av_read_frame(decoder->format, decoder->packet);
                    if (status < 0 || decoder->packet->stream_index == decoder->streamIndex) break;
                    av_packet_unref(decoder->packet);
                }
                if (VAIsCancelled(decoder)) return AVERROR_EXIT;
                if (status == AVERROR_EOF) {
                    status = avcodec_send_packet(decoder->codec, NULL);
                    if (status < 0 && status != AVERROR_EOF) return status;
                    decoder->sentEOF = 1;
                    continue;
                }
                if (status < 0) return status;
                decoder->packetPending = 1;
            }
            status = avcodec_send_packet(decoder->codec, decoder->packet);
            if (status == AVERROR(EAGAIN)) continue;
            av_packet_unref(decoder->packet);
            decoder->packetPending = 0;
            if (status < 0) return status;
        }
    }
    return AVERROR_EXIT;
}
