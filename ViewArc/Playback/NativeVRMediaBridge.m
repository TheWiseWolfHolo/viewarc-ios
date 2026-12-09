#include "NativeVRMediaBridge.h"
#include <errno.h>
#include <math.h>
#include <stdatomic.h>
#include <string.h>

@import Libavutil;
@import Libavcodec;
@import Libavformat;
@import Libswresample;
@import CoreMedia;
@import VideoToolbox;

struct VANativeVRSession {
    AVFormatContext *format;
    AVIOContext *io;
    atomic_uint_fast64_t requested;
    uint64_t reading;
    double origin;
    double videoDuration;
};

struct VANativeVRPacket { AVPacket *value; };

struct VANativeVRDecoder {
    AVCodecContext *codec;
    AVFrame *frame;
    AVSubtitle subtitle;
    SwrContext *resampler;
    AVChannelLayout inputLayout;
    int inputRate;
    int inputFormat;
    uint8_t *pcm;
    unsigned int pcmCapacity;
    AVRational timeBase;
    double origin;
    double nextTime;
    double videoDuration;
    bool hasAudioPTS;
};

static const int VAPCMRate = 48000;
static const int VAPCMChannels = 2;

static int VAReadInterrupted(void *opaque) {
    VANativeVRSession *session = opaque;
    return atomic_load_explicit(&session->requested, memory_order_relaxed) != session->reading;
}

VANativeVRSession *VANativeVRCreate(void) {
    VANativeVRSession *session = av_mallocz(sizeof(*session));
    if (session) atomic_init(&session->requested, 0);
    return session;
}

void VANativeVRInterrupt(VANativeVRSession *session, uint64_t serial) {
    atomic_store_explicit(&session->requested, serial, memory_order_relaxed);
}

void VANativeVRBeginRead(VANativeVRSession *session, uint64_t serial) {
    session->reading = serial;
    if (session->io && session->io->error == AVERROR_EXIT) {
        session->io->error = 0;
        session->io->eof_reached = 0;
    }
}

static int VARejectNestedIO(AVFormatContext *format, AVIOContext **io, const char *url, int flags, AVDictionary **options) {
    return AVERROR(EACCES);
}

static double VAStreamTime(int64_t timestamp, AVRational timeBase, double origin, double missing) {
    return timestamp == AV_NOPTS_VALUE ? missing : timestamp * av_q2d(timeBase) - origin;
}

int32_t VANativeVROpen(VANativeVRSession *session, const char *url, int32_t preferredAudioIndex, VANativeVRMediaInfo *info) {
    // The URL comes from MediaRelay. Its token and any resolved upstream URL stay out of diagnostics.
    if (strncmp(url, "http://127.0.0.1:", sizeof("http://127.0.0.1:") - 1) != 0) return AVERROR(EINVAL);
    AVIOInterruptCB interrupt = { .callback = VAReadInterrupted, .opaque = session };
    AVDictionary *options = NULL;
    int status = av_dict_set(&options, "protocol_whitelist", "http,tcp", 0);
    if (status >= 0) status = av_dict_set(&options, "http_proxy", "", 0);
    if (status >= 0) status = av_dict_set(&options, "rw_timeout", "15000000", 0);
    if (status >= 0) status = avio_open2(&session->io, url, AVIO_FLAG_READ, &interrupt, &options);
    av_dict_free(&options);
    if (status < 0) return status;
    session->format = avformat_alloc_context();
    if (!session->format) return AVERROR(ENOMEM);
    session->format->pb = session->io;
    session->format->flags |= AVFMT_FLAG_CUSTOM_IO;
    session->format->interrupt_callback = interrupt;
    session->format->io_open = VARejectNestedIO;
    status = av_dict_set(&options, "format_whitelist", "mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,mpeg,mpegts,avi,flv,asf,ogg", 0);
    if (status < 0) {
        avformat_free_context(session->format);
        session->format = NULL;
    }
    if (status >= 0) status = avformat_open_input(&session->format, url, NULL, &options);
    av_dict_free(&options);
    if (status < 0) return status;
    int video = av_find_best_stream(session->format, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    if (video < 0) return VA_NATIVE_VR_FALLBACK_REQUIRED;
    AVStream *stream = session->format->streams[video];
    AVCodecParameters *parameters = stream->codecpar;
    if (parameters->width <= 0 || parameters->height <= 0 || stream->time_base.num <= 0) {
        status = avformat_find_stream_info(session->format, NULL);
        if (status < 0) return status;
    }
    const AVPacketSideData *dovi = av_packet_side_data_get(parameters->coded_side_data, parameters->nb_coded_side_data, AV_PKT_DATA_DOVI_CONF);
    if (dovi && dovi->size >= sizeof(AVDOVIDecoderConfigurationRecord) && ((const AVDOVIDecoderConfigurationRecord *)dovi->data)->dv_profile == 5) {
        return VA_NATIVE_VR_FALLBACK_REQUIRED;
    }
    int audio = preferredAudioIndex;
    if (audio < 0 || audio >= session->format->nb_streams || session->format->streams[audio]->codecpar->codec_type != AVMEDIA_TYPE_AUDIO) {
        audio = av_find_best_stream(session->format, AVMEDIA_TYPE_AUDIO, -1, video, NULL, 0);
    }
    const AVPacketSideData *stereo = av_packet_side_data_get(parameters->coded_side_data, parameters->nb_coded_side_data, AV_PKT_DATA_STEREO3D);
    const AVStereo3D *stereoLayout = stereo && stereo->size >= sizeof(AVStereo3D) ? (const AVStereo3D *)stereo->data : NULL;
    const AVPacketSideData *spherical = av_packet_side_data_get(parameters->coded_side_data, parameters->nb_coded_side_data, AV_PKT_DATA_SPHERICAL);
    const AVSphericalMapping *mapping = spherical && spherical->size >= sizeof(AVSphericalMapping) ? (const AVSphericalMapping *)spherical->data : NULL;
    int projection = 0;
    if (mapping) {
        switch (mapping->projection) {
            case AV_SPHERICAL_RECTILINEAR: break;
            case AV_SPHERICAL_HALF_EQUIRECTANGULAR: projection = 1; break;
            case AV_SPHERICAL_EQUIRECTANGULAR: projection = 2; break;
            case AV_SPHERICAL_FISHEYE:
            case AV_SPHERICAL_PARAMETRIC_IMMERSIVE: projection = 3; break;
            default: projection = -1; break;
        }
    }
    int packing = 0;
    if (stereoLayout && stereoLayout->type == AV_STEREO3D_SIDEBYSIDE) packing = 1;
    if (stereoLayout && stereoLayout->type == AV_STEREO3D_TOPBOTTOM) packing = 2;
    double fps = av_q2d(av_guess_frame_rate(session->format, stream, NULL));
    session->videoDuration = isfinite(fps) && fps > 0 ? 1 / fps : 1.0 / 30;
    double origin = VAStreamTime(session->format->start_time, AV_TIME_BASE_Q, 0, INFINITY);
    if (!isfinite(origin)) {
        for (int i = 0; i < session->format->nb_streams; i++) {
            AVStream *candidate = session->format->streams[i];
            enum AVMediaType type = candidate->codecpar->codec_type;
            if (type == AVMEDIA_TYPE_VIDEO || type == AVMEDIA_TYPE_AUDIO) {
                origin = fmin(origin, VAStreamTime(candidate->start_time, candidate->time_base, 0, INFINITY));
            }
        }
    }
    session->origin = isfinite(origin) ? origin : 0;
    double duration = VAStreamTime(session->format->duration, AV_TIME_BASE_Q, 0, 0);
    if (duration <= 0) duration = VAStreamTime(stream->duration, stream->time_base, 0, 0);
    *info = (VANativeVRMediaInfo){
        .duration = duration,
        .framesPerSecond = fps, .videoIndex = video, .audioIndex = audio >= 0 ? audio : -1,
        .width = parameters->width, .height = parameters->height, .projection = projection, .stereo = packing,
        .eyeSwap = stereoLayout && (stereoLayout->flags & AV_STEREO3D_FLAG_INVERT),
        .seekable = session->format->pb && (session->format->pb->seekable & AVIO_SEEKABLE_NORMAL),
        .hdr = parameters->color_trc == AVCOL_TRC_SMPTE2084 || parameters->color_trc == AVCOL_TRC_ARIB_STD_B67,
    };
    return 0;
}

void VANativeVRClose(VANativeVRSession *session) {
    avformat_close_input(&session->format);
    avio_closep(&session->io);
    av_free(session);
}

int32_t VANativeVRTrackCount(const VANativeVRSession *session) { return session->format->nb_streams; }

VANativeVRTrackInfo VANativeVRTrack(const VANativeVRSession *session, int32_t index) {
    AVStream *stream = session->format->streams[index];
    const AVCodecDescriptor *codec = avcodec_descriptor_get(stream->codecpar->codec_id);
    const AVDictionaryEntry *language = av_dict_get(stream->metadata, "language", NULL, 0);
    const AVDictionaryEntry *title = av_dict_get(stream->metadata, "title", NULL, 0);
    enum AVMediaType type = stream->codecpar->codec_type;
    int kind = type == AVMEDIA_TYPE_AUDIO ? VA_NATIVE_VR_AUDIO : type == AVMEDIA_TYPE_SUBTITLE ? VA_NATIVE_VR_SUBTITLE : -1;
    return (VANativeVRTrackInfo){ .kind = kind, .text = codec && (codec->props & AV_CODEC_PROP_TEXT_SUB),
        .language = language ? language->value : NULL, .title = title ? title->value : NULL, .codec = codec ? codec->name : NULL };
}

int32_t VANativeVRSeek(VANativeVRSession *session, double seconds, bool keyframeOnly) {
    double absolute = (seconds + session->origin) * AV_TIME_BASE;
    if (!isfinite(absolute) || absolute <= (double)INT64_MIN || absolute >= (double)INT64_MAX) return AVERROR(EINVAL);
    int64_t target = llround(absolute);
    session->io->error = 0;
    session->io->eof_reached = 0;
    int32_t status = avformat_seek_file(session->format, -1, INT64_MIN, target, target, 0);
    if (status < 0 && keyframeOnly) {
        status = avformat_seek_file(session->format, -1, target, target, INT64_MAX, 0);
    }
    return status;
}

VANativeVRPacket *VANativeVRReadPacket(VANativeVRSession *session, VANativeVRPacketInfo *info, int32_t *result) {
    VANativeVRPacket *packet = av_mallocz(sizeof(*packet));
    if (!packet) { *result = AVERROR(ENOMEM); return NULL; }
    packet->value = av_packet_alloc();
    if (!packet->value) { *result = AVERROR(ENOMEM); av_free(packet); return NULL; }
    int status = av_read_frame(session->format, packet->value);
    if (status < 0) {
        VANativeVRFreePacket(packet);
        *result = status == AVERROR_EOF ? 0 : status;
        return NULL;
    }
    AVPacket *value = packet->value;
    AVRational base = session->format->streams[value->stream_index]->time_base;
    *info = (VANativeVRPacketInfo){ .streamIndex = value->stream_index, .byteCount = value->size,
        .duration = value->duration * av_q2d(base), .pts = VAStreamTime(value->pts, base, session->origin, NAN),
        .isKeyframe = (value->flags & AV_PKT_FLAG_KEY) != 0 };
    *result = 1;
    return packet;
}

void VANativeVRFreePacket(VANativeVRPacket *packet) {
    av_packet_free(&packet->value);
    av_free(packet);
}

static enum AVPixelFormat VAHardwareFormat(AVCodecContext *codec, const enum AVPixelFormat *formats) {
    for (; *formats != AV_PIX_FMT_NONE; formats++) {
        if (*formats == AV_PIX_FMT_VIDEOTOOLBOX) return *formats;
    }
    return AV_PIX_FMT_NONE;
}

void VANativeVRFreeDecoder(VANativeVRDecoder *decoder) {
    avcodec_free_context(&decoder->codec);
    av_frame_free(&decoder->frame);
    avsubtitle_free(&decoder->subtitle);
    swr_free(&decoder->resampler);
    av_channel_layout_uninit(&decoder->inputLayout);
    av_freep(&decoder->pcm);
    av_free(decoder);
}

void VANativeVRFlushDecoder(VANativeVRDecoder *decoder, double startTime) {
    avcodec_flush_buffers(decoder->codec);
    av_frame_unref(decoder->frame);
    avsubtitle_free(&decoder->subtitle);
    swr_free(&decoder->resampler);
    decoder->codec->skip_frame = AVDISCARD_DEFAULT;
    decoder->nextTime = startTime;
    decoder->hasAudioPTS = false;
}

void VANativeVRSetSkipNonReference(VANativeVRDecoder *decoder, bool skip) {
    if (decoder && decoder->codec) {
        decoder->codec->skip_frame = skip ? AVDISCARD_NONREF : AVDISCARD_DEFAULT;
    }
}

bool VANativeVRVideoErrorCanReopen(int32_t code) {
    // FFmpeg maps an invalidated VideoToolbox session to UNKNOWN and a failed reconfiguration to EXTERNAL.
    return code == AVERROR_UNKNOWN || code == AVERROR_EXTERNAL;
}

static bool VAHardwareSupported(enum AVCodecID codec) {
    switch (codec) {
        case AV_CODEC_ID_H264: return VTIsHardwareDecodeSupported(kCMVideoCodecType_H264);
        case AV_CODEC_ID_HEVC: return VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC);
        case AV_CODEC_ID_AV1: return VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1);
        case AV_CODEC_ID_VP9: return VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9);
        case AV_CODEC_ID_MPEG2VIDEO: return VTIsHardwareDecodeSupported(kCMVideoCodecType_MPEG2Video);
        case AV_CODEC_ID_MPEG4: return VTIsHardwareDecodeSupported(kCMVideoCodecType_MPEG4Video);
        default: return false;
    }
}

VANativeVRDecoder *VANativeVRMakeDecoder(const VANativeVRSession *session, int32_t index, double startTime, int32_t *result) {
    *result = AVERROR_STREAM_NOT_FOUND;
    if (index < 0 || index >= session->format->nb_streams) return NULL;
    const AVStream *stream = session->format->streams[index];
    bool video = stream->codecpar->codec_type == AVMEDIA_TYPE_VIDEO;
    const AVCodec *codec = avcodec_find_decoder(stream->codecpar->codec_id);
    *result = video ? VA_NATIVE_VR_FALLBACK_REQUIRED : AVERROR_DECODER_NOT_FOUND;
    if (!codec || (video && !VAHardwareSupported(codec->id))) return NULL;
    VANativeVRDecoder *decoder = av_mallocz(sizeof(*decoder));
    *result = AVERROR(ENOMEM);
    if (!decoder) return NULL;
    decoder->codec = avcodec_alloc_context3(codec);
    decoder->frame = av_frame_alloc();
    if (!decoder->codec || !decoder->frame) goto failed;
    *result = avcodec_parameters_to_context(decoder->codec, stream->codecpar);
    if (*result < 0) goto failed;
    decoder->timeBase = stream->time_base;
    decoder->origin = session->origin;
    decoder->nextTime = startTime;
    decoder->videoDuration = session->videoDuration;
    decoder->codec->pkt_timebase = stream->time_base;
    decoder->codec->thread_count = 1;
    if (video) {
        const AVCodecHWConfig *config;
        for (int i = 0; (config = avcodec_get_hw_config(codec, i)); i++) {
            if (config->pix_fmt == AV_PIX_FMT_VIDEOTOOLBOX && (config->methods & AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX)) break;
        }
        *result = VA_NATIVE_VR_FALLBACK_REQUIRED;
        if (!config || av_hwdevice_ctx_create(&decoder->codec->hw_device_ctx, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, NULL, NULL, 0) < 0) goto failed;
        decoder->codec->get_format = VAHardwareFormat;
    }
    *result = avcodec_open2(decoder->codec, codec, NULL);
    if (*result < 0) goto failed;
    return decoder;
failed:
    VANativeVRFreeDecoder(decoder);
    return NULL;
}

int32_t VANativeVRSendPacket(VANativeVRDecoder *decoder, const VANativeVRPacket *packet) {
    int status = avcodec_send_packet(decoder->codec, packet ? packet->value : NULL);
    return status == AVERROR_EOF ? 0 : status;
}

static uint32_t VAPeakNits(AVCodecContext *codec, AVFrame *frame) {
    const AVFrameSideData *light = av_frame_get_side_data(frame, AV_FRAME_DATA_CONTENT_LIGHT_LEVEL);
    const AVPacketSideData *codedLight = av_packet_side_data_get(codec->coded_side_data, codec->nb_coded_side_data,
                                                                AV_PKT_DATA_CONTENT_LIGHT_LEVEL);
    const AVContentLightMetadata *cll = NULL;
    if (light && light->size >= sizeof(*cll)) cll = (const AVContentLightMetadata *)light->data;
    else if (codedLight && codedLight->size >= sizeof(*cll)) cll = (const AVContentLightMetadata *)codedLight->data;
    if (cll && cll->MaxCLL > 0 && cll->MaxCLL <= 10000) return cll->MaxCLL;
    const AVFrameSideData *display = av_frame_get_side_data(frame, AV_FRAME_DATA_MASTERING_DISPLAY_METADATA);
    const AVPacketSideData *codedDisplay = av_packet_side_data_get(codec->coded_side_data, codec->nb_coded_side_data,
                                                                  AV_PKT_DATA_MASTERING_DISPLAY_METADATA);
    const AVMasteringDisplayMetadata *mastering = NULL;
    if (display && display->size >= sizeof(*mastering)) mastering = (const AVMasteringDisplayMetadata *)display->data;
    else if (codedDisplay && codedDisplay->size >= sizeof(*mastering)) mastering = (const AVMasteringDisplayMetadata *)codedDisplay->data;
    if (mastering && mastering->has_luminance && mastering->max_luminance.den > 0) {
        double peak = av_q2d(mastering->max_luminance);
        if (peak >= 1 && peak <= 10000) return (uint32_t)round(peak);
    }
    return 0;
}

CVPixelBufferRef VANativeVRReceiveVideo(VANativeVRDecoder *decoder, VANativeVRVideoInfo *info, int32_t *result) {
    AVFrame *frame = decoder->frame;
    int status = avcodec_receive_frame(decoder->codec, frame);
    if (status < 0) {
        *result = status == AVERROR(EAGAIN) || status == AVERROR_EOF ? 0 : status;
        return NULL;
    }
    CVPixelBufferRef buffer = frame->format == AV_PIX_FMT_VIDEOTOOLBOX ? (CVPixelBufferRef)frame->data[3] : NULL;
    if (buffer) CVPixelBufferRetain(buffer);
    double pts = VAStreamTime(frame->best_effort_timestamp, decoder->timeBase, decoder->origin, decoder->nextTime);
    double duration = frame->duration > 0 ? frame->duration * av_q2d(decoder->timeBase) : decoder->videoDuration;
    enum AVColorTransferCharacteristic transfer = frame->color_trc == AVCOL_TRC_UNSPECIFIED ? decoder->codec->color_trc : frame->color_trc;
    enum AVColorPrimaries primaries = frame->color_primaries == AVCOL_PRI_UNSPECIFIED ? decoder->codec->color_primaries : frame->color_primaries;
    enum AVColorSpace matrix = frame->colorspace == AVCOL_SPC_UNSPECIFIED ? decoder->codec->colorspace : frame->colorspace;
    if (matrix == AVCOL_SPC_BT2020_CL) {
        if (buffer) CVPixelBufferRelease(buffer);
        av_frame_unref(frame);
        *result = VA_NATIVE_VR_FALLBACK_REQUIRED;
        return NULL;
    }
    *info = (VANativeVRVideoInfo){ .pts = pts, .duration = duration,
        .transfer = transfer == AVCOL_TRC_SMPTE2084 ? 1 : transfer == AVCOL_TRC_ARIB_STD_B67 ? 2 : 0,
        .primaries = primaries == AVCOL_PRI_BT2020 ? 2 : primaries == AVCOL_PRI_SMPTE432 ? 1 : 0,
        .matrix = matrix == AVCOL_SPC_BT2020_NCL ? 3 : matrix == AVCOL_SPC_BT709 ? 2
            : matrix == AVCOL_SPC_BT470BG || matrix == AVCOL_SPC_SMPTE170M ? 1 : 0,
        .peakNits = transfer == AVCOL_TRC_SMPTE2084 ? VAPeakNits(decoder->codec, frame) : 0,
        .fullRange = frame->color_range == AVCOL_RANGE_JPEG || (frame->color_range == AVCOL_RANGE_UNSPECIFIED && decoder->codec->color_range == AVCOL_RANGE_JPEG),
    };
    decoder->nextTime = pts + duration;
    av_frame_unref(frame);
    *result = buffer ? 1 : VA_NATIVE_VR_FALLBACK_REQUIRED;
    return buffer;
}

static int VASetupResampler(VANativeVRDecoder *decoder, AVFrame *frame) {
    if (frame->sample_rate <= 0 || frame->ch_layout.nb_channels <= 0) return AVERROR_INVALIDDATA;
    AVChannelLayout layout = {0};
    int status = 0;
    if (frame->ch_layout.order == AV_CHANNEL_ORDER_UNSPEC) av_channel_layout_default(&layout, frame->ch_layout.nb_channels);
    else status = av_channel_layout_copy(&layout, &frame->ch_layout);
    if (status >= 0 && (!decoder->resampler || decoder->inputRate != frame->sample_rate || decoder->inputFormat != frame->format ||
        av_channel_layout_compare(&decoder->inputLayout, &layout) != 0)) {
        AVChannelLayout output = AV_CHANNEL_LAYOUT_STEREO;
        swr_free(&decoder->resampler);
        av_channel_layout_uninit(&decoder->inputLayout);
        status = av_channel_layout_copy(&decoder->inputLayout, &layout);
        if (status >= 0) status = swr_alloc_set_opts2(&decoder->resampler, &output, AV_SAMPLE_FMT_FLT, VAPCMRate,
                                                     &layout, frame->format, frame->sample_rate, 0, NULL);
        if (status >= 0) status = swr_init(decoder->resampler);
        decoder->inputRate = frame->sample_rate;
        decoder->inputFormat = frame->format;
    }
    av_channel_layout_uninit(&layout);
    return status;
}

int32_t VANativeVRReceiveAudio(VANativeVRDecoder *decoder, const float **pcm, double *pts) {
    AVFrame *frame = decoder->frame;
    for (;;) {
        int status = avcodec_receive_frame(decoder->codec, frame);
        bool draining = status == AVERROR_EOF;
        if (status == AVERROR(EAGAIN) || (draining && !decoder->resampler)) return 0;
        if (status < 0 && !draining) return status;
        if (!draining) {
            status = VASetupResampler(decoder, frame);
            if (status < 0) { av_frame_unref(frame); return status; }
            double input = VAStreamTime(frame->best_effort_timestamp, decoder->timeBase, decoder->origin, NAN);
            if (isfinite(input)) {
                double mapped = input - (double)swr_get_delay(decoder->resampler, VAPCMRate) / VAPCMRate;
                if (!decoder->hasAudioPTS || fabs(mapped - decoder->nextTime) > 0.015) {
                    decoder->nextTime = mapped;
                }
                decoder->hasAudioPTS = true;
            }
        }
        int capacity = swr_get_out_samples(decoder->resampler, draining ? 0 : frame->nb_samples);
        if (capacity < 0 || capacity > 10 * VAPCMRate) {
            av_frame_unref(frame);
            return capacity < 0 ? capacity : AVERROR_INVALIDDATA;
        }
        if (capacity == 0 && draining) return 0;
        av_fast_malloc(&decoder->pcm, &decoder->pcmCapacity, capacity * VAPCMChannels * sizeof(float));
        if (!decoder->pcm) { av_frame_unref(frame); return AVERROR(ENOMEM); }
        uint8_t *output[] = {decoder->pcm};
        int samples = swr_convert(decoder->resampler, output, capacity, draining ? NULL : (const uint8_t **)frame->extended_data,
                                  draining ? 0 : frame->nb_samples);
        av_frame_unref(frame);
        if (samples == 0 && !draining) continue;
        if (samples > 0) {
            *pcm = (const float *)decoder->pcm;
            *pts = decoder->nextTime;
            decoder->nextTime += (double)samples / VAPCMRate;
        }
        return samples;
    }
}

const char *VANativeVRDecodeText(VANativeVRDecoder *decoder, const VANativeVRPacket *packet, double *start, double *end) {
    avsubtitle_free(&decoder->subtitle);
    int decoded = 0;
    if (avcodec_decode_subtitle2(decoder->codec, &decoder->subtitle, &decoded, packet->value) < 0 || !decoded) return NULL;
    double pts = VAStreamTime(packet->value->pts, decoder->timeBase, decoder->origin, NAN);
    if (!isfinite(pts)) return NULL;
    *start = pts + decoder->subtitle.start_display_time / 1000.0;
    double duration = decoder->subtitle.end_display_time / 1000.0;
    *end = pts + (duration > 0 && duration < 3600 ? duration : packet->value->duration * av_q2d(decoder->timeBase));
    for (unsigned int i = 0; i < decoder->subtitle.num_rects; i++) {
        AVSubtitleRect *rect = decoder->subtitle.rects[i];
        if (rect->text) return rect->text;
        if (rect->ass) {
            const char *text = rect->ass;
            for (int commas = 0; commas < 8; commas++) {
                text = strchr(text, ',');
                if (!text) return NULL;
                text++;
            }
            return text;
        }
    }
    return NULL;
}
