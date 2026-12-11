#include "NativeVRMediaBridge.h"
#include <errno.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <time.h>

@import Libavutil;
@import Libavcodec;
@import Libavformat;
@import Libswresample;
@import CoreMedia;
@import VideoToolbox;

#define VA_VT_QUEUE_CAP 16
#define VA_VT_META_CAP 32

typedef struct {
    CVPixelBufferRef buffer;
    double pts;
    double duration;
} VAVTQueuedFrame;

typedef struct {
    uint64_t epoch;
    double pts;
    double duration;
    bool inFlight;
} VAVTFrameMeta;

struct VANativeVRSession {
    AVFormatContext *format;
    AVIOContext *io;
    atomic_uint_fast64_t requested;
    atomic_bool disableDirectVT;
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
    // Direct asynchronous VideoToolbox pipeline for length-prefixed H.264/HEVC streams.
    VTDecompressionSessionRef vtSession;
    CMVideoFormatDescriptionRef vtFormat;
    atomic_bool *vtDisableFlag;
    pthread_mutex_t vtLock;
    pthread_cond_t vtCond;
    bool vtSyncInitialized;
    VAVTQueuedFrame vtQueue[VA_VT_QUEUE_CAP];
    VAVTFrameMeta vtMetaRing[VA_VT_META_CAP];
    uint32_t vtMetaSeq;
    int vtCount;
    int vtInFlight;
    int vtReorderDepth;
    int vtMaxInFlight;
    double vtLastOutputPTS;
    uint64_t vtEpoch;
    int vtConsecutiveBadFrames;
    bool vtIsHEVC;
    bool vtNeedsReset;
    bool vtDropHEVCRASL;
    bool vtHasContainerPrimaries;
    bool vtHasContainerMatrix;
    bool vtFlushing;
    bool vtDraining;
    bool vtSkipNonRef;
    bool vtObservedReorder;
    OSStatus vtError;
    VANativeVRVideoInfo vtBaseInfo;
};

static const int VAPCMRate = 48000;
static const int VAPCMChannels = 2;

static int VAReadInterrupted(void *opaque) {
    VANativeVRSession *session = opaque;
    return atomic_load_explicit(&session->requested, memory_order_relaxed) != session->reading;
}

VANativeVRSession *VANativeVRCreate(void) {
    VANativeVRSession *session = av_mallocz(sizeof(*session));
    if (session) {
        atomic_init(&session->requested, 0);
        atomic_init(&session->disableDirectVT, false);
    }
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
    (void)format;
    (void)io;
    (void)url;
    (void)flags;
    (void)options;
    return AVERROR(EACCES);
}

static double VAStreamTime(int64_t timestamp, AVRational timeBase, double origin, double missing) {
    return timestamp == AV_NOPTS_VALUE ? missing : timestamp * av_q2d(timeBase) - origin;
}

static int VAOpenInput(VANativeVRSession *session, const char *url, bool local) {
    AVIOInterruptCB interrupt = { .callback = VAReadInterrupted, .opaque = session };
    AVDictionary *options = NULL;
    int status = av_dict_set(&options, "protocol_whitelist", local ? "file" : "http,tcp", 0);
    if (!local && status >= 0) status = av_dict_set(&options, "http_proxy", "", 0);
    if (!local && status >= 0) status = av_dict_set(&options, "rw_timeout", "15000000", 0);
    if (status >= 0) status = avio_open2(&session->io, url, AVIO_FLAG_READ, &interrupt, &options);
    av_dict_free(&options);
    if (status < 0) return status;
    session->format = avformat_alloc_context();
    if (!session->format) return AVERROR(ENOMEM);
    session->format->pb = session->io;
    session->format->flags |= AVFMT_FLAG_CUSTOM_IO;
    session->format->interrupt_callback = interrupt;
    session->format->io_open = VARejectNestedIO;
    const char *formats = local
        ? "mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,mpeg,mpegts,avi,flv,asf,ogg,mxf,rm,nut,mpegvideo,h264,hevc"
        : "mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,mpeg,mpegts,avi,flv,asf,ogg";
    status = av_dict_set(&options, "format_whitelist", formats, 0);
    if (local && status >= 0) status = av_dict_set(&options, "protocol_whitelist", "file", 0);
    if (status < 0) {
        avformat_free_context(session->format);
        session->format = NULL;
    }
    if (status >= 0) status = avformat_open_input(&session->format, url, NULL, &options);
    av_dict_free(&options);
    return status;
}

static int VAReadMediaInfo(VANativeVRSession *session, int32_t preferredAudioIndex, bool probing, VANativeVRMediaInfo *info) {
    int video = av_find_best_stream(session->format, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    if (video < 0) return VA_NATIVE_VR_FALLBACK_REQUIRED;
    AVStream *stream = session->format->streams[video];
    if (probing && (stream->disposition & AV_DISPOSITION_ATTACHED_PIC)) return VA_NATIVE_VR_FALLBACK_REQUIRED;
    AVCodecParameters *parameters = stream->codecpar;
    if (!probing && (parameters->width <= 0 || parameters->height <= 0 || stream->time_base.num <= 0)) {
        int status = avformat_find_stream_info(session->format, NULL);
        if (status < 0) return status;
    }
    const AVPacketSideData *dovi = av_packet_side_data_get(parameters->coded_side_data, parameters->nb_coded_side_data, AV_PKT_DATA_DOVI_CONF);
    if (!probing && dovi && dovi->size >= sizeof(AVDOVIDecoderConfigurationRecord) && ((const AVDOVIDecoderConfigurationRecord *)dovi->data)->dv_profile == 5) {
        return VA_NATIVE_VR_FALLBACK_REQUIRED;
    }
    int audio = preferredAudioIndex;
    if (audio < 0 || (unsigned int)audio >= session->format->nb_streams || session->format->streams[audio]->codecpar->codec_type != AVMEDIA_TYPE_AUDIO) {
        audio = av_find_best_stream(session->format, AVMEDIA_TYPE_AUDIO, -1, video, NULL, 0);
    }
    const AVPacketSideData *stereo = av_packet_side_data_get(parameters->coded_side_data, parameters->nb_coded_side_data, AV_PKT_DATA_STEREO3D);
    const AVStereo3D *stereoLayout = stereo && stereo->size >= sizeof(AVStereo3D) ? (const AVStereo3D *)stereo->data : NULL;
    const AVPacketSideData *spherical = av_packet_side_data_get(parameters->coded_side_data, parameters->nb_coded_side_data, AV_PKT_DATA_SPHERICAL);
    const AVSphericalMapping *mapping = spherical && spherical->size >= sizeof(AVSphericalMapping) ? (const AVSphericalMapping *)spherical->data : NULL;
    const char *container = session->format->iformat->name;
    bool isQuickTime = strncmp(container, "mov,", sizeof("mov,") - 1) == 0;
    int projection = 0;
    uint32_t cubePadding = 0;
    if (mapping) {
        switch (mapping->projection) {
            case AV_SPHERICAL_RECTILINEAR: break;
            case AV_SPHERICAL_HALF_EQUIRECTANGULAR: projection = 1; break;
            case AV_SPHERICAL_EQUIRECTANGULAR: projection = 2; break;
            case AV_SPHERICAL_EQUIRECTANGULAR_TILE:
                // SV3D signals a centered hemisphere by cropping one quarter off each horizontal edge.
                projection = !mapping->bound_top && !mapping->bound_bottom &&
                    llabs((int64_t)mapping->bound_left - 0x40000000LL) <= 1 &&
                    llabs((int64_t)mapping->bound_right - 0x40000000LL) <= 1 ? 1 : -1;
                break;
            case AV_SPHERICAL_FISHEYE:
            case AV_SPHERICAL_PARAMETRIC_IMMERSIVE: projection = 3; break;
            case AV_SPHERICAL_CUBEMAP: projection = 4; cubePadding = mapping->padding; break;
            default: projection = -1; break;
        }
    }
    // FFmpeg exposes linear cubemaps in AVSphericalMapping. An explicitly named EAC tag is separate.
    const AVDictionaryEntry *projectionTag = av_dict_get(stream->metadata, "projection", NULL, 0);
    if (!projectionTag) projectionTag = av_dict_get(session->format->metadata, "projection", NULL, 0);
    if (projectionTag && (strcasecmp(projectionTag->value, "eac") == 0 ||
                          strcasecmp(projectionTag->value, "equiangularcubemap") == 0)) projection = 5;
    int packing = 0;
    bool eyeSwap = false;
    if (stereoLayout) {
        if (stereoLayout->type == AV_STEREO3D_SIDEBYSIDE) packing = 1;
        if (stereoLayout->type == AV_STEREO3D_TOPBOTTOM) packing = 2;
        // Matroska can synthesize 2D side data from a missing StereoMode element.
        if (stereoLayout->type == AV_STEREO3D_2D && isQuickTime) packing = 3;
        eyeSwap = (stereoLayout->flags & AV_STEREO3D_FLAG_INVERT) != 0;
    }
    if (!packing) {
        const AVDictionaryEntry *tag = av_dict_get(stream->metadata, "stereo_mode", NULL, 0);
        if (tag) {
            if (strcmp(tag->value, "left_right") == 0) packing = 1;
            if (strcmp(tag->value, "right_left") == 0) { packing = 1; eyeSwap = true; }
            if (strcmp(tag->value, "top_bottom") == 0) packing = 2;
            if (strcmp(tag->value, "bottom_top") == 0) { packing = 2; eyeSwap = true; }
        }
    }
    double fps = av_q2d(av_guess_frame_rate(session->format, stream, NULL));
    session->videoDuration = isfinite(fps) && fps > 0 ? 1 / fps : 1.0 / 30;
    double origin = VAStreamTime(session->format->start_time, AV_TIME_BASE_Q, 0, INFINITY);
    if (!isfinite(origin)) {
        for (unsigned int i = 0; i < session->format->nb_streams; i++) {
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
    if (isQuickTime) {
        const AVDictionaryEntry *brand = av_dict_get(session->format->metadata, "major_brand", NULL, 0);
        if (!brand || strcmp(brand->value, "qt  ") == 0) container = "mov";
        else if (strncmp(brand->value, "3g2", 3) == 0) container = "3g2";
        else if (strncmp(brand->value, "3g", 2) == 0) container = "3gp";
        else container = "mp4";
    }
    *info = (VANativeVRMediaInfo){
        .duration = duration,
        .bitRate = session->format->bit_rate, .container = container,
        .framesPerSecond = fps, .videoIndex = video, .audioIndex = audio >= 0 ? audio : -1,
        .width = parameters->width, .height = parameters->height, .projection = projection, .stereo = packing,
        .cubePadding = cubePadding, .eyeSwap = (packing == 1 || packing == 2) && eyeSwap,
        .seekable = session->format->pb && (session->format->pb->seekable & AVIO_SEEKABLE_NORMAL),
        .hdr = parameters->color_trc == AVCOL_TRC_SMPTE2084 || parameters->color_trc == AVCOL_TRC_ARIB_STD_B67,
    };
    return 0;
}

static int VAReadRelay(VANativeVRSession *session, const char *url, int32_t preferredAudioIndex,
                       bool probing, VANativeVRMediaInfo *info) {
    // The URL comes from MediaRelay. Its token and any resolved upstream URL stay out of diagnostics.
    if (strncmp(url, "http://127.0.0.1:", sizeof("http://127.0.0.1:") - 1) != 0) return AVERROR(EINVAL);
    int status = VAOpenInput(session, url, false);
    return status < 0 ? status : VAReadMediaInfo(session, preferredAudioIndex, probing, info);
}

int32_t VANativeVROpen(VANativeVRSession *session, const char *url, int32_t preferredAudioIndex, VANativeVRMediaInfo *info) {
    return VAReadRelay(session, url, preferredAudioIndex, false, info);
}

int32_t VANativeVRProbeRelay(VANativeVRSession *session, const char *url, VANativeVRMediaInfo *info) {
    return VAReadRelay(session, url, -1, true, info);
}

int32_t VANativeVROpenLocal(VANativeVRSession *session, const char *path, int32_t preferredAudioIndex, VANativeVRMediaInfo *info) {
    if (path[0] != '/') return AVERROR(EINVAL);
    int status = VAOpenInput(session, path, true);
    return status < 0 ? status : VAReadMediaInfo(session, preferredAudioIndex, false, info);
}

int32_t VANativeVRProbeLocal(VANativeVRSession *session, const char *path, VANativeVRMediaInfo *info) {
    if (path[0] != '/') return AVERROR(EINVAL);
    int status = VAOpenInput(session, path, true);
    if (status < 0) return status;
    status = avformat_find_stream_info(session->format, NULL);
    return status < 0 ? status : VAReadMediaInfo(session, -1, true, info);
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
    AVCodecParameters *parameters = stream->codecpar;
    enum AVMediaType type = parameters->codec_type;
    int kind = -1;
    if (type == AVMEDIA_TYPE_AUDIO) kind = VA_NATIVE_VR_AUDIO;
    else if (type == AVMEDIA_TYPE_SUBTITLE) kind = VA_NATIVE_VR_SUBTITLE;
    else if (type == AVMEDIA_TYPE_VIDEO && !(stream->disposition & AV_DISPOSITION_ATTACHED_PIC)) kind = VA_NATIVE_VR_VIDEO;
    return (VANativeVRTrackInfo){ .kind = kind, .text = codec && (codec->props & AV_CODEC_PROP_TEXT_SUB),
        .isDefault = (stream->disposition & AV_DISPOSITION_DEFAULT) != 0,
        .isForced = (stream->disposition & AV_DISPOSITION_FORCED) != 0,
        .hdr = parameters->color_trc == AVCOL_TRC_SMPTE2084 || parameters->color_trc == AVCOL_TRC_ARIB_STD_B67,
        .width = parameters->width, .height = parameters->height, .channels = parameters->ch_layout.nb_channels,
        .bitRate = parameters->bit_rate, .codecTag = parameters->codec_tag,
        .language = language ? language->value : NULL, .title = title ? title->value : NULL, .codec = codec ? codec->name : NULL };
}

int32_t VANativeVRSeek(VANativeVRSession *session, double seconds, bool keyframeOnly) {
    (void)keyframeOnly;
    double absolute = (seconds + session->origin) * AV_TIME_BASE;
    if (!isfinite(absolute) || absolute <= (double)INT64_MIN || absolute >= (double)INT64_MAX) return AVERROR(EINVAL);
    int64_t target = llround(absolute);
    session->io->error = 0;
    session->io->eof_reached = 0;
    int32_t status = avformat_seek_file(session->format, -1, INT64_MIN, target, target, 0);
    if (status < 0) {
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
    (void)codec;
    for (; *formats != AV_PIX_FMT_NONE; formats++) {
        if (*formats == AV_PIX_FMT_VIDEOTOOLBOX) return *formats;
    }
    return AV_PIX_FMT_NONE;
}

static void VAVTClearQueueLocked(VANativeVRDecoder *decoder) {
    for (int i = 0; i < decoder->vtCount; i++) {
        if (decoder->vtQueue[i].buffer) CVPixelBufferRelease(decoder->vtQueue[i].buffer);
        decoder->vtQueue[i].buffer = NULL;
    }
    decoder->vtCount = 0;
}

static int32_t VAMapVTError(OSStatus status) {
    if (status == kVTVideoDecoderUnsupportedDataFormatErr || status == kVTCouldNotFindVideoDecoderErr) {
        return VA_NATIVE_VR_FALLBACK_REQUIRED;
    }
    if (status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr) {
        return AVERROR_EXTERNAL;
    }
    return AVERROR_UNKNOWN;
}

static int32_t VAHandleDirectVTError(VANativeVRDecoder *decoder, OSStatus status) {
    // iOS can report a decoder malfunction when reclaiming the session in the background.
    if (status == kVTParameterErr || status == kVTVideoDecoderUnsupportedDataFormatErr
        || status == kVTCouldNotFindVideoDecoderErr || status == kVTVideoDecoderBadDataErr
        || status == kVTVideoDecoderReferenceMissingErr) {
        atomic_store_explicit(decoder->vtDisableFlag, true, memory_order_relaxed);
    }
    return VAMapVTError(status);
}

static int VAClassifyHEVCPacket(const uint8_t *data, int size) {
    // Returns 1 for RASL leading frames (drop after open-GOP CRA seek), 2 for IDR/trailing VCL (end RASL window), 0 otherwise.
    int pos = 0;
    bool sawRASL = false;
    bool sawClosingVCL = false;
    while (pos + 4 < size) {
        uint32_t nalLen = ((uint32_t)data[pos] << 24)
            | ((uint32_t)data[pos + 1] << 16)
            | ((uint32_t)data[pos + 2] << 8)
            | (uint32_t)data[pos + 3];
        pos += 4;
        if (nalLen == 0 || nalLen > (uint32_t)(size - pos)) break;
        uint8_t nalType = (data[pos] >> 1) & 0x3F;
        if (nalType == 8 || nalType == 9) {
            sawRASL = true;
        } else if (nalType <= 5 || (nalType >= 18 && nalType <= 20)) {
            sawClosingVCL = true;
        }
        pos += (int)nalLen;
    }
    if (sawRASL) return 1;
    if (sawClosingVCL) return 2;
    return 0;
}

static void VAFillVTColorInfo(VANativeVRVideoInfo *info,
                              CVPixelBufferRef buffer,
                              bool hasContainerPrimaries,
                              bool hasContainerMatrix) {
    if (!buffer) return;
    CFTypeRef tf = CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, NULL);
    if (tf) {
        if (CFGetTypeID(tf) == CFStringGetTypeID()) {
            if (CFEqual(tf, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ)) info->transfer = 1;
            else if (CFEqual(tf, kCVImageBufferTransferFunction_ITU_R_2100_HLG)) info->transfer = 2;
        }
        CFRelease(tf);
    }
    if (!hasContainerPrimaries) {
        CFTypeRef cp = CVBufferCopyAttachment(buffer, kCVImageBufferColorPrimariesKey, NULL);
        if (cp) {
            if (CFGetTypeID(cp) == CFStringGetTypeID()) {
                if (CFEqual(cp, kCVImageBufferColorPrimaries_ITU_R_2020)) info->primaries = 2;
                else if (CFEqual(cp, kCVImageBufferColorPrimaries_P3_D65)) info->primaries = 1;
            }
            CFRelease(cp);
        }
    }
    if (!hasContainerMatrix) {
        CFTypeRef mx = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, NULL);
        if (mx) {
            if (CFGetTypeID(mx) == CFStringGetTypeID()) {
                if (CFEqual(mx, kCVImageBufferYCbCrMatrix_ITU_R_2020)) info->matrix = 3;
                else if (CFEqual(mx, kCVImageBufferYCbCrMatrix_ITU_R_709_2)) info->matrix = 2;
                else if (CFEqual(mx, kCVImageBufferYCbCrMatrix_ITU_R_601_4)) info->matrix = 1;
            }
            CFRelease(mx);
        }
    }
    if (info->transfer == 1 && info->peakNits == 0) {
        CFTypeRef cll = CVBufferCopyAttachment(buffer, kCVImageBufferContentLightLevelInfoKey, NULL);
        if (cll) {
            if (CFGetTypeID(cll) == CFDataGetTypeID() && CFDataGetLength((CFDataRef)cll) >= 4) {
                const uint8_t *b = CFDataGetBytePtr((CFDataRef)cll);
                uint32_t maxCLL = ((uint32_t)b[0] << 8) | (uint32_t)b[1];
                if (maxCLL > 0 && maxCLL <= 10000) info->peakNits = maxCLL;
            }
            CFRelease(cll);
        }
        if (info->peakNits == 0) {
            CFTypeRef mdcv = CVBufferCopyAttachment(buffer, kCVImageBufferMasteringDisplayColorVolumeKey, NULL);
            if (mdcv) {
                if (CFGetTypeID(mdcv) == CFDataGetTypeID() && CFDataGetLength((CFDataRef)mdcv) >= 24) {
                    const uint8_t *b = CFDataGetBytePtr((CFDataRef)mdcv);
                    uint32_t maxLumRaw = ((uint32_t)b[16] << 24) | ((uint32_t)b[17] << 16)
                        | ((uint32_t)b[18] << 8) | (uint32_t)b[19];
                    uint32_t peak = (uint32_t)llround((double)maxLumRaw / 10000.0);
                    if (peak >= 1 && peak <= 10000) info->peakNits = peak;
                }
                CFRelease(mdcv);
            }
        }
    }
}

static void VAVTOutputCallback(void *decompressionOutputRefCon,
                               void *sourceFrameRefCon,
                               OSStatus status,
                               VTDecodeInfoFlags infoFlags,
                               CVImageBufferRef imageBuffer,
                               CMTime presentationTimeStamp,
                               CMTime presentationDuration) {
    VANativeVRDecoder *decoder = (VANativeVRDecoder *)decompressionOutputRefCon;
    uint32_t slot = (uint32_t)((uintptr_t)sourceFrameRefCon & (VA_VT_META_CAP - 1));

    pthread_mutex_lock(&decoder->vtLock);
    VAVTFrameMeta meta = decoder->vtMetaRing[slot];
    if (meta.epoch == decoder->vtEpoch && meta.inFlight && !decoder->vtFlushing) {
        decoder->vtMetaRing[slot].inFlight = false;
        decoder->vtInFlight--;
        if (status == noErr && imageBuffer != NULL) {
            decoder->vtConsecutiveBadFrames = 0;
            double pts = meta.pts;
            double duration = meta.duration;
            if (!isfinite(pts) && CMTIME_IS_NUMERIC(presentationTimeStamp)) {
                pts = CMTimeGetSeconds(presentationTimeStamp);
            }
            if ((!isfinite(duration) || duration <= 0) && CMTIME_IS_NUMERIC(presentationDuration)) {
                duration = CMTimeGetSeconds(presentationDuration);
            }
            if (!isfinite(duration) || duration <= 0) duration = decoder->videoDuration;
            if (isfinite(pts) && decoder->vtCount < VA_VT_QUEUE_CAP) {
                if (pts < decoder->vtLastOutputPTS) decoder->vtObservedReorder = true;
                decoder->vtLastOutputPTS = pts;
                CVPixelBufferRetain(imageBuffer);
                int pos = decoder->vtCount;
                while (pos > 0 && decoder->vtQueue[pos - 1].pts > pts) {
                    decoder->vtQueue[pos] = decoder->vtQueue[pos - 1];
                    pos--;
                }
                decoder->vtQueue[pos] = (VAVTQueuedFrame){ .buffer = imageBuffer, .pts = pts, .duration = duration };
                decoder->vtCount++;
            }
        } else if (!(infoFlags & kVTDecodeInfo_FrameDropped) && status != noErr) {
            if (status == kVTVideoDecoderReferenceMissingErr || status == kVTVideoDecoderBadDataErr) {
                decoder->vtConsecutiveBadFrames++;
                if (decoder->vtConsecutiveBadFrames > 12 && decoder->vtError == noErr) {
                    decoder->vtError = status;
                }
            } else if (decoder->vtError == noErr) {
                decoder->vtError = status;
            }
        }
    }
    pthread_cond_broadcast(&decoder->vtCond);
    pthread_mutex_unlock(&decoder->vtLock);
}

static uint32_t VAPeakNitsFromSideData(const AVPacketSideData *sideData, int count) {
    if (!sideData || count <= 0) return 0;
    const AVPacketSideData *codedLight = av_packet_side_data_get(sideData, count, AV_PKT_DATA_CONTENT_LIGHT_LEVEL);
    if (codedLight && codedLight->size >= sizeof(AVContentLightMetadata)) {
        const AVContentLightMetadata *cll = (const AVContentLightMetadata *)codedLight->data;
        if (cll->MaxCLL > 0 && cll->MaxCLL <= 10000) return cll->MaxCLL;
    }
    const AVPacketSideData *codedDisplay = av_packet_side_data_get(sideData, count, AV_PKT_DATA_MASTERING_DISPLAY_METADATA);
    if (codedDisplay && codedDisplay->size >= sizeof(AVMasteringDisplayMetadata)) {
        const AVMasteringDisplayMetadata *mastering = (const AVMasteringDisplayMetadata *)codedDisplay->data;
        if (mastering->has_luminance && mastering->max_luminance.den > 0) {
            double peak = av_q2d(mastering->max_luminance);
            if (peak >= 1 && peak <= 10000) return (uint32_t)round(peak);
        }
    }
    return 0;
}

static bool VASetupDirectVT(VANativeVRDecoder *decoder, VANativeVRSession *session, const AVStream *stream) {
    if (atomic_load_explicit(&session->disableDirectVT, memory_order_relaxed)) return false;
    const AVCodecParameters *par = stream->codecpar;
    bool isHEVC = par->codec_id == AV_CODEC_ID_HEVC;
    bool isH264 = par->codec_id == AV_CODEC_ID_H264;
    if (!isHEVC && !isH264) return false;
    if (par->width <= 0 || par->height <= 0 || !par->extradata) return false;
    if (par->color_space == AVCOL_SPC_BT2020_CL) return false;
    if (par->bits_per_raw_sample > 10) return false;
    if (par->format != AV_PIX_FMT_NONE
        && par->format != AV_PIX_FMT_YUV420P
        && par->format != AV_PIX_FMT_YUVJ420P
        && par->format != AV_PIX_FMT_YUV420P10LE
        && par->format != AV_PIX_FMT_NV12
        && par->format != AV_PIX_FMT_P010LE) {
        return false;
    }
    // Require MP4/MKV length-prefixed avcC/hvcC extradata with 4-byte NAL length field and populated parameter sets.
    bool tenBit = par->format == AV_PIX_FMT_YUV420P10LE || par->format == AV_PIX_FMT_P010LE || par->bits_per_raw_sample == 10;
    if (isHEVC) {
        if (par->extradata_size < 23 || par->extradata[0] != 1 || (par->extradata[21] & 0x03) != 3) return false;
        if (par->extradata[22] == 0) return false;
        int chromaFormat = par->extradata[16] & 0x03;
        int lumaDepthMinus8 = par->extradata[17] & 0x07;
        int chromaDepthMinus8 = par->extradata[18] & 0x07;
        if (chromaFormat != 1 || lumaDepthMinus8 > 2 || chromaDepthMinus8 > 2) return false;
        if (lumaDepthMinus8 == 2 || chromaDepthMinus8 == 2) tenBit = true;
    } else {
        if (par->extradata_size < 7 || par->extradata[0] != 1 || (par->extradata[4] & 0x03) != 3) return false;
        if ((par->extradata[5] & 0x1F) == 0) return false;
        uint8_t profile = par->extradata[1];
        if (profile != 66 && profile != 77 && profile != 88 && profile != 100) return false;
        if (tenBit) return false;
    }

    bool fullRange = par->color_range == AVCOL_RANGE_JPEG || par->format == AV_PIX_FMT_YUVJ420P;
    OSType videoRangeFormat = tenBit
        ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    OSType fullRangeFormat = tenBit
        ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    OSType pixelFormat = fullRange ? fullRangeFormat : videoRangeFormat;

    CFMutableDictionaryRef atoms = CFDictionaryCreateMutable(kCFAllocatorDefault, 1,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDataRef extra = CFDataCreate(kCFAllocatorDefault, par->extradata, par->extradata_size);
    CFMutableDictionaryRef extensions = CFDictionaryCreateMutable(kCFAllocatorDefault, 2,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFMutableDictionaryRef attrs = CFDictionaryCreateMutable(kCFAllocatorDefault, 3,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFMutableDictionaryRef ioProps = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    bool specifySingleRange = par->color_range != AVCOL_RANGE_UNSPECIFIED || par->format == AV_PIX_FMT_YUVJ420P;
    CFTypeRef pixFmtValue = NULL;
    if (specifySingleRange) {
        pixFmtValue = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &pixelFormat);
    } else {
        CFNumberRef videoNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &videoRangeFormat);
        CFNumberRef fullNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &fullRangeFormat);
        if (videoNum && fullNum) {
            const void *formats[2] = { videoNum, fullNum };
            pixFmtValue = CFArrayCreate(kCFAllocatorDefault, formats, 2, &kCFTypeArrayCallBacks);
        }
        if (videoNum) CFRelease(videoNum);
        if (fullNum) CFRelease(fullNum);
    }
    if (!atoms || !extra || !extensions || !attrs || !ioProps || !pixFmtValue) {
        if (atoms) CFRelease(atoms);
        if (extra) CFRelease(extra);
        if (extensions) CFRelease(extensions);
        if (attrs) CFRelease(attrs);
        if (ioProps) CFRelease(ioProps);
        if (pixFmtValue) CFRelease(pixFmtValue);
        return false;
    }

    CFDictionarySetValue(atoms, isHEVC ? CFSTR("hvcC") : CFSTR("avcC"), extra);
    CFDictionarySetValue(extensions, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms, atoms);
    CFDictionarySetValue(attrs, kCVPixelBufferPixelFormatTypeKey, pixFmtValue);
    CFDictionarySetValue(attrs, kCVPixelBufferMetalCompatibilityKey, kCFBooleanTrue);
    CFDictionarySetValue(attrs, kCVPixelBufferIOSurfacePropertiesKey, ioProps);

    CMVideoFormatDescriptionRef format = NULL;
    OSStatus status = CMVideoFormatDescriptionCreate(kCFAllocatorDefault,
        isHEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
        par->width, par->height, extensions, &format);

    CFRelease(atoms);
    CFRelease(extra);
    CFRelease(extensions);
    CFRelease(ioProps);
    CFRelease(pixFmtValue);

    if (status != noErr || !format) {
        CFRelease(attrs);
        if (format) CFRelease(format);
        return false;
    }

    pthread_mutex_init(&decoder->vtLock, NULL);
    pthread_cond_init(&decoder->vtCond, NULL);
    decoder->vtSyncInitialized = true;

    VTDecompressionOutputCallbackRecord cb = {
        .decompressionOutputCallback = VAVTOutputCallback,
        .decompressionOutputRefCon = decoder,
    };
    VTDecompressionSessionRef vtSession = NULL;
    status = VTDecompressionSessionCreate(kCFAllocatorDefault, format, NULL, attrs, &cb, &vtSession);
    CFRelease(attrs);
    if (status != noErr || !vtSession) {
        CFRelease(format);
        pthread_cond_destroy(&decoder->vtCond);
        pthread_mutex_destroy(&decoder->vtLock);
        decoder->vtSyncInitialized = false;
        return false;
    }

    VTSessionSetProperty(vtSession, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
    decoder->vtFormat = format;
    decoder->vtSession = vtSession;
    decoder->vtDisableFlag = &session->disableDirectVT;
    decoder->vtEpoch = 1;
    decoder->vtIsHEVC = isHEVC;
    decoder->vtNeedsReset = false;
    decoder->vtDropHEVCRASL = isHEVC;
    decoder->vtConsecutiveBadFrames = 0;
    decoder->vtHasContainerPrimaries = par->color_primaries != AVCOL_PRI_UNSPECIFIED;
    decoder->vtHasContainerMatrix = par->color_space != AVCOL_SPC_UNSPECIFIED;
    bool ultraHighRes = par->width >= 5000;
    int maxDepth = ultraHighRes ? 4 : 6;
    int delay = par->video_delay > 0 ? par->video_delay : 3;
    decoder->vtReorderDepth = delay < maxDepth ? delay : maxDepth;
    decoder->vtMaxInFlight = ultraHighRes ? 4 : (decoder->vtReorderDepth > 4 ? decoder->vtReorderDepth + 2 : 6);
    decoder->vtObservedReorder = par->video_delay > 0;
    decoder->vtLastOutputPTS = -INFINITY;
    decoder->vtBaseInfo = (VANativeVRVideoInfo){
        .pts = 0,
        .duration = decoder->videoDuration,
        .transfer = par->color_trc == AVCOL_TRC_SMPTE2084 ? 1 : par->color_trc == AVCOL_TRC_ARIB_STD_B67 ? 2 : 0,
        .primaries = par->color_primaries == AVCOL_PRI_BT2020 ? 2 : par->color_primaries == AVCOL_PRI_SMPTE432 ? 1 : 0,
        .matrix = par->color_space == AVCOL_SPC_BT2020_NCL ? 3 : par->color_space == AVCOL_SPC_BT709 ? 2
            : par->color_space == AVCOL_SPC_BT470BG || par->color_space == AVCOL_SPC_SMPTE170M ? 1 : 0,
        .peakNits = VAPeakNitsFromSideData(par->coded_side_data, par->nb_coded_side_data),
        .fullRange = fullRange,
    };
    return true;
}

void VANativeVRFreeDecoder(VANativeVRDecoder *decoder) {
    if (decoder->vtSession) {
        pthread_mutex_lock(&decoder->vtLock);
        decoder->vtFlushing = true;
        decoder->vtEpoch++;
        VAVTClearQueueLocked(decoder);
        pthread_cond_broadcast(&decoder->vtCond);
        pthread_mutex_unlock(&decoder->vtLock);

        VTDecompressionSessionWaitForAsynchronousFrames(decoder->vtSession);
        VTDecompressionSessionInvalidate(decoder->vtSession);
        CFRelease(decoder->vtSession);
        decoder->vtSession = NULL;
    }
    if (decoder->vtFormat) {
        CFRelease(decoder->vtFormat);
        decoder->vtFormat = NULL;
    }
    if (decoder->vtSyncInitialized) {
        pthread_mutex_lock(&decoder->vtLock);
        VAVTClearQueueLocked(decoder);
        pthread_mutex_unlock(&decoder->vtLock);
        pthread_cond_destroy(&decoder->vtCond);
        pthread_mutex_destroy(&decoder->vtLock);
        decoder->vtSyncInitialized = false;
    }
    avcodec_free_context(&decoder->codec);
    av_frame_free(&decoder->frame);
    avsubtitle_free(&decoder->subtitle);
    swr_free(&decoder->resampler);
    av_channel_layout_uninit(&decoder->inputLayout);
    av_freep(&decoder->pcm);
    av_free(decoder);
}

void VANativeVRFlushDecoder(VANativeVRDecoder *decoder, double startTime) {
    if (decoder->vtSession) {
        pthread_mutex_lock(&decoder->vtLock);
        decoder->vtFlushing = true;
        decoder->vtEpoch++;
        decoder->vtSkipNonRef = false;
        VAVTClearQueueLocked(decoder);
        pthread_cond_broadcast(&decoder->vtCond);
        pthread_mutex_unlock(&decoder->vtLock);

        VTDecompressionSessionWaitForAsynchronousFrames(decoder->vtSession);
        VTSessionSetProperty(decoder->vtSession,
            kVTDecompressionPropertyKey_OnlyTheseFrames,
            kVTDecompressionProperty_OnlyTheseFrames_AllFrames);

        pthread_mutex_lock(&decoder->vtLock);
        VAVTClearQueueLocked(decoder);
        memset(decoder->vtMetaRing, 0, sizeof(decoder->vtMetaRing));
        decoder->vtInFlight = 0;
        decoder->vtConsecutiveBadFrames = 0;
        decoder->vtLastOutputPTS = -INFINITY;
        decoder->vtNeedsReset = true;
        decoder->vtDropHEVCRASL = decoder->vtIsHEVC;
        decoder->vtFlushing = false;
        decoder->vtDraining = false;
        decoder->vtError = noErr;
        pthread_cond_broadcast(&decoder->vtCond);
        pthread_mutex_unlock(&decoder->vtLock);
        decoder->nextTime = startTime;
        return;
    }
    avcodec_flush_buffers(decoder->codec);
    av_frame_unref(decoder->frame);
    avsubtitle_free(&decoder->subtitle);
    swr_free(&decoder->resampler);
    decoder->codec->skip_frame = AVDISCARD_DEFAULT;
    decoder->nextTime = startTime;
    decoder->hasAudioPTS = false;
}

void VANativeVRSetSkipNonReference(VANativeVRDecoder *decoder, bool skip) {
    if (!decoder) return;
    if (decoder->vtSession) {
        pthread_mutex_lock(&decoder->vtLock);
        decoder->vtSkipNonRef = skip;
        pthread_mutex_unlock(&decoder->vtLock);
        VTSessionSetProperty(decoder->vtSession,
            kVTDecompressionPropertyKey_OnlyTheseFrames,
            skip ? kVTDecompressionProperty_OnlyTheseFrames_NonDroppableFrames
                 : kVTDecompressionProperty_OnlyTheseFrames_AllFrames);
        return;
    }
    if (decoder->codec) {
        decoder->codec->skip_frame = skip ? AVDISCARD_NONREF : AVDISCARD_DEFAULT;
    }
}

bool VANativeVRVideoErrorCanReopen(int32_t code) {
    // FFmpeg maps an invalidated VideoToolbox session to UNKNOWN and a failed reconfiguration to EXTERNAL.
    return code == AVERROR_UNKNOWN || code == AVERROR_EXTERNAL;
}

bool VANativeVRAudioErrorIsInvalidData(int32_t code) { return code == AVERROR_INVALIDDATA; }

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

VANativeVRDecoder *VANativeVRMakeDecoder(VANativeVRSession *session, int32_t index, double startTime, int32_t *result) {
    *result = AVERROR_STREAM_NOT_FOUND;
    if (index < 0 || (unsigned int)index >= session->format->nb_streams) return NULL;
    const AVStream *stream = session->format->streams[index];
    bool video = stream->codecpar->codec_type == AVMEDIA_TYPE_VIDEO;
    const AVCodec *codec = avcodec_find_decoder(stream->codecpar->codec_id);
    *result = video ? VA_NATIVE_VR_FALLBACK_REQUIRED : AVERROR_DECODER_NOT_FOUND;
    if (!codec || (video && !VAHardwareSupported(codec->id))) return NULL;
    VANativeVRDecoder *decoder = av_mallocz(sizeof(*decoder));
    *result = AVERROR(ENOMEM);
    if (!decoder) return NULL;
    decoder->timeBase = stream->time_base;
    decoder->origin = session->origin;
    decoder->nextTime = startTime;
    decoder->videoDuration = session->videoDuration;
    if (video && VASetupDirectVT(decoder, session, stream)) {
        *result = 0;
        return decoder;
    }
    decoder->codec = avcodec_alloc_context3(codec);
    decoder->frame = av_frame_alloc();
    if (!decoder->codec || !decoder->frame) goto failed;
    *result = avcodec_parameters_to_context(decoder->codec, stream->codecpar);
    if (*result < 0) goto failed;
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
    if (decoder->vtSession) {
        if (!packet) {
            OSStatus status = VTDecompressionSessionFinishDelayedFrames(decoder->vtSession);
            if (status != noErr) return VAHandleDirectVTError(decoder, status);
            status = VTDecompressionSessionWaitForAsynchronousFrames(decoder->vtSession);
            if (status != noErr) return VAHandleDirectVTError(decoder, status);
            pthread_mutex_lock(&decoder->vtLock);
            decoder->vtDraining = true;
            pthread_cond_broadcast(&decoder->vtCond);
            pthread_mutex_unlock(&decoder->vtLock);
            return 0;
        }
        AVPacket *pkt = packet->value;
        if (!pkt || !pkt->data || pkt->size <= 0) return 0;
        if (av_packet_get_side_data(pkt, AV_PKT_DATA_NEW_EXTRADATA, NULL) != NULL) {
            if (decoder->vtDisableFlag) atomic_store_explicit(decoder->vtDisableFlag, true, memory_order_relaxed);
            return AVERROR_EXTERNAL;
        }
        if (decoder->vtDropHEVCRASL) {
            int cls = VAClassifyHEVCPacket(pkt->data, pkt->size);
            if (cls == 1) return 0;
            if (cls == 2) decoder->vtDropHEVCRASL = false;
        }

        int64_t rawPTS = pkt->pts != AV_NOPTS_VALUE ? pkt->pts : pkt->dts;
        double pktPTS = VAStreamTime(rawPTS, decoder->timeBase, decoder->origin, decoder->nextTime);
        double pktDur = pkt->duration > 0 ? pkt->duration * av_q2d(decoder->timeBase) : decoder->videoDuration;
        if (!isfinite(pktDur) || pktDur <= 0) pktDur = decoder->videoDuration;

        pthread_mutex_lock(&decoder->vtLock);
        if (pkt->pts != AV_NOPTS_VALUE && pkt->dts != AV_NOPTS_VALUE && pkt->pts != pkt->dts) {
            decoder->vtObservedReorder = true;
        }
        if (decoder->vtSkipNonRef && (pkt->flags & AV_PKT_FLAG_DISPOSABLE)) {
            pthread_mutex_unlock(&decoder->vtLock);
            return 0;
        }
        int waitTimeouts = 0;
        while (decoder->vtError == noErr
               && !decoder->vtFlushing
               && decoder->vtInFlight > 0
               && (decoder->vtInFlight >= decoder->vtMaxInFlight
                   || (decoder->vtInFlight + decoder->vtCount) >= VA_VT_QUEUE_CAP - 1)) {
            struct timespec ts;
            clock_gettime(CLOCK_REALTIME, &ts);
            ts.tv_nsec += 200L * 1000L * 1000L;
            if (ts.tv_nsec >= 1000000000L) {
                ts.tv_sec += 1;
                ts.tv_nsec -= 1000000000L;
            }
            int waitErr = pthread_cond_timedwait(&decoder->vtCond, &decoder->vtLock, &ts);
            if (waitErr == ETIMEDOUT) {
                waitTimeouts++;
                pthread_mutex_unlock(&decoder->vtLock);
                OSStatus waitStatus = waitTimeouts == 1
                    ? VTDecompressionSessionFinishDelayedFrames(decoder->vtSession)
                    : VTDecompressionSessionWaitForAsynchronousFrames(decoder->vtSession);
                if (waitStatus != noErr) return VAHandleDirectVTError(decoder, waitStatus);
                pthread_mutex_lock(&decoder->vtLock);
                if (waitTimeouts >= 2) {
                    if (decoder->vtInFlight > 0) {
                        memset(decoder->vtMetaRing, 0, sizeof(decoder->vtMetaRing));
                        decoder->vtInFlight = 0;
                    }
                    break;
                }
            }
        }
        if (decoder->vtError != noErr) {
            OSStatus err = decoder->vtError;
            decoder->vtError = noErr;
            pthread_mutex_unlock(&decoder->vtLock);
            return VAHandleDirectVTError(decoder, err);
        }
        if (decoder->vtFlushing) {
            pthread_mutex_unlock(&decoder->vtLock);
            return 0;
        }
        uint64_t epoch = decoder->vtEpoch;
        uint32_t slot;
        do {
            slot = decoder->vtMetaSeq++ & (VA_VT_META_CAP - 1);
        } while (decoder->vtMetaRing[slot].inFlight);
        decoder->vtMetaRing[slot] = (VAVTFrameMeta){
            .epoch = epoch,
            .pts = pktPTS,
            .duration = pktDur,
            .inFlight = true,
        };
        decoder->vtInFlight++;
        decoder->vtDraining = false;
        bool needsReset = decoder->vtNeedsReset;
        decoder->vtNeedsReset = false;
        pthread_mutex_unlock(&decoder->vtLock);

        CMBlockBufferRef block = NULL;
        OSStatus status = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, (size_t)pkt->size,
            kCFAllocatorDefault, NULL, 0, (size_t)pkt->size, kCMBlockBufferAssureMemoryNowFlag, &block);
        if (status == noErr && block) {
            status = CMBlockBufferReplaceDataBytes(pkt->data, block, 0, (size_t)pkt->size);
        }
        decoder->nextTime = pktPTS + pktDur;

        CMSampleBufferRef sample = NULL;
        if (status == noErr && block) {
            size_t sampleSize = (size_t)pkt->size;
            CMSampleTimingInfo timing = {
                .duration = CMTimeMakeWithSeconds(pktDur, 90000),
                .presentationTimeStamp = CMTimeMakeWithSeconds(pktPTS, 90000),
                .decodeTimeStamp = pkt->dts != AV_NOPTS_VALUE
                    ? CMTimeMakeWithSeconds(VAStreamTime(pkt->dts, decoder->timeBase, decoder->origin, pktPTS), 90000)
                    : kCMTimeInvalid
            };
            status = CMSampleBufferCreateReady(kCFAllocatorDefault, block, decoder->vtFormat,
                1, 1, &timing, 1, &sampleSize, &sample);
        }
        if (block) CFRelease(block);

        if (status == noErr && sample) {
            if (needsReset) {
                CMSetAttachment(sample, kCMSampleBufferAttachmentKey_ResetDecoderBeforeDecoding,
                                kCFBooleanTrue, kCMAttachmentMode_ShouldPropagate);
            }
            VTDecodeFrameFlags flags = kVTDecodeFrame_EnableAsynchronousDecompression;
            VTDecodeInfoFlags infoFlags = 0;
            status = VTDecompressionSessionDecodeFrame(decoder->vtSession, sample, flags,
                (void *)(uintptr_t)slot, &infoFlags);
        } else if (status == noErr) {
            status = kVTParameterErr;
        }
        if (sample) CFRelease(sample);
        if (status != noErr) {
            pthread_mutex_lock(&decoder->vtLock);
            if (epoch == decoder->vtEpoch && decoder->vtMetaRing[slot].epoch == epoch && decoder->vtMetaRing[slot].inFlight) {
                decoder->vtMetaRing[slot].inFlight = false;
                if (decoder->vtInFlight > 0) decoder->vtInFlight--;
            }
            if (needsReset) decoder->vtNeedsReset = true;
            pthread_cond_broadcast(&decoder->vtCond);
            pthread_mutex_unlock(&decoder->vtLock);
            return VAHandleDirectVTError(decoder, status);
        }
        return 0;
    }
    int status = avcodec_send_packet(decoder->codec, packet ? packet->value : NULL);
    return status == AVERROR_EOF ? 0 : status;
}

static uint32_t VAPeakNits(AVCodecContext *codec, AVFrame *frame) {
    const AVFrameSideData *light = av_frame_get_side_data(frame, AV_FRAME_DATA_CONTENT_LIGHT_LEVEL);
    if (light && light->size >= sizeof(AVContentLightMetadata)) {
        const AVContentLightMetadata *cll = (const AVContentLightMetadata *)light->data;
        if (cll->MaxCLL > 0 && cll->MaxCLL <= 10000) return cll->MaxCLL;
    }
    const AVFrameSideData *display = av_frame_get_side_data(frame, AV_FRAME_DATA_MASTERING_DISPLAY_METADATA);
    if (display && display->size >= sizeof(AVMasteringDisplayMetadata)) {
        const AVMasteringDisplayMetadata *mastering = (const AVMasteringDisplayMetadata *)display->data;
        if (mastering->has_luminance && mastering->max_luminance.den > 0) {
            double peak = av_q2d(mastering->max_luminance);
            if (peak >= 1 && peak <= 10000) return (uint32_t)round(peak);
        }
    }
    return VAPeakNitsFromSideData(codec->coded_side_data, codec->nb_coded_side_data);
}

CVPixelBufferRef VANativeVRReceiveVideo(VANativeVRDecoder *decoder, VANativeVRVideoInfo *info, int32_t *result) {
    if (decoder->vtSession) {
        pthread_mutex_lock(&decoder->vtLock);
        if (decoder->vtError != noErr) {
            OSStatus err = decoder->vtError;
            decoder->vtError = noErr;
            pthread_mutex_unlock(&decoder->vtLock);
            *result = VAHandleDirectVTError(decoder, err);
            return NULL;
        }
        int threshold = decoder->vtDraining || !decoder->vtObservedReorder
            ? 1 : decoder->vtReorderDepth + 1;
        if (decoder->vtCount < threshold) {
            pthread_mutex_unlock(&decoder->vtLock);
            *result = 0;
            return NULL;
        }
        VAVTQueuedFrame out = decoder->vtQueue[0];
        for (int i = 1; i < decoder->vtCount; i++) {
            decoder->vtQueue[i - 1] = decoder->vtQueue[i];
        }
        decoder->vtCount--;
        pthread_cond_broadcast(&decoder->vtCond);
        pthread_mutex_unlock(&decoder->vtLock);

        *info = decoder->vtBaseInfo;
        info->pts = out.pts;
        info->duration = out.duration;
        OSType pixelFormat = CVPixelBufferGetPixelFormatType(out.buffer);
        info->fullRange = pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange;
        VAFillVTColorInfo(info, out.buffer, decoder->vtHasContainerPrimaries, decoder->vtHasContainerMatrix);
        if (info->transfer != 1) info->peakNits = 0;
        *result = 1;
        return out.buffer;
    }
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
