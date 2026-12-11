#ifndef VIEWARC_NATIVE_VR_MEDIA_BRIDGE_H
#define VIEWARC_NATIVE_VR_MEDIA_BRIDGE_H

#include <CoreVideo/CoreVideo.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct VANativeVRSession VANativeVRSession;
typedef struct VANativeVRPacket VANativeVRPacket;
typedef struct VANativeVRDecoder VANativeVRDecoder;

enum {
    VA_NATIVE_VR_FALLBACK_REQUIRED = -20001,
    VA_NATIVE_VR_VIDEO = 0,
    VA_NATIVE_VR_AUDIO = 1,
    VA_NATIVE_VR_SUBTITLE = 2,
};

typedef struct {
    double duration;
    double framesPerSecond;
    int64_t bitRate;
    const char * _Nullable container;
    int32_t videoIndex;
    int32_t audioIndex;
    int32_t width;
    int32_t height;
    int32_t projection;
    int32_t stereo;
    uint32_t cubePadding;
    bool eyeSwap;
    bool seekable;
    bool hdr;
} VANativeVRMediaInfo;

typedef struct {
    int32_t kind;
    bool text;
    bool isDefault;
    bool isForced;
    bool hdr;
    int32_t width;
    int32_t height;
    int32_t channels;
    int64_t bitRate;
    uint32_t codecTag;
    const char * _Nullable language;
    const char * _Nullable title;
    const char * _Nullable codec;
} VANativeVRTrackInfo;

typedef struct {
    int32_t streamIndex;
    int32_t byteCount;
    double duration;
    double pts;
    bool isKeyframe;
} VANativeVRPacketInfo;

typedef struct {
    double pts;
    double duration;
    uint32_t transfer;
    uint32_t primaries;
    uint32_t matrix;
    uint32_t peakNits;
    bool fullRange;
} VANativeVRVideoInfo;

VANativeVRSession * _Nullable VANativeVRCreate(void);
// Only interrupt may be called on a different thread from the demuxer.
void VANativeVRInterrupt(VANativeVRSession * _Nonnull session, uint64_t serial);
void VANativeVRBeginRead(VANativeVRSession * _Nonnull session, uint64_t serial);
int32_t VANativeVROpen(VANativeVRSession * _Nonnull session, const char * _Nonnull loopbackURL,
                      int32_t preferredAudioIndex, VANativeVRMediaInfo * _Nonnull info);
int32_t VANativeVROpenLocal(VANativeVRSession * _Nonnull session, const char * _Nonnull path,
                           int32_t preferredAudioIndex, VANativeVRMediaInfo * _Nonnull info);
// Metadata pointers belong to the session and must be copied before closing it.
int32_t VANativeVRProbeLocal(VANativeVRSession * _Nonnull session, const char * _Nonnull path,
                            VANativeVRMediaInfo * _Nonnull info);
int32_t VANativeVRProbeRelay(VANativeVRSession * _Nonnull session, const char * _Nonnull loopbackURL,
                            VANativeVRMediaInfo * _Nonnull info);
void VANativeVRClose(VANativeVRSession * _Nonnull session);
int32_t VANativeVRTrackCount(const VANativeVRSession * _Nonnull session);
VANativeVRTrackInfo VANativeVRTrack(const VANativeVRSession * _Nonnull session, int32_t index);
int32_t VANativeVRSeek(VANativeVRSession * _Nonnull session, double seconds, bool keyframeOnly);
// Read and receive return 1 for output, 0 for end of input (or when a decoder needs input), and a negative error otherwise.
VANativeVRPacket * _Nullable VANativeVRReadPacket(VANativeVRSession * _Nonnull session,
    VANativeVRPacketInfo * _Nonnull info, int32_t * _Nonnull result);
void VANativeVRFreePacket(VANativeVRPacket * _Nonnull packet);
VANativeVRDecoder * _Nullable VANativeVRMakeDecoder(VANativeVRSession * _Nonnull session,
    int32_t index, double startTime, int32_t * _Nonnull result);
void VANativeVRFreeDecoder(VANativeVRDecoder * _Nonnull decoder);
void VANativeVRFlushDecoder(VANativeVRDecoder * _Nonnull decoder, double startTime);
void VANativeVRSetSkipNonReference(VANativeVRDecoder * _Nonnull decoder, bool skip);
bool VANativeVRVideoErrorCanReopen(int32_t code);
bool VANativeVRAudioErrorIsInvalidData(int32_t code);
int32_t VANativeVRSendPacket(VANativeVRDecoder * _Nonnull decoder, const VANativeVRPacket * _Nullable packet);
CVPixelBufferRef _Nullable VANativeVRReceiveVideo(VANativeVRDecoder * _Nonnull decoder,
    VANativeVRVideoInfo * _Nonnull info, int32_t * _Nonnull result) CF_RETURNS_RETAINED;
int32_t VANativeVRReceiveAudio(VANativeVRDecoder * _Nonnull decoder, const float * _Nullable * _Nonnull pcm,
    double * _Nonnull pts);
// The returned UTF-8 text and PCM belong to the decoder and are valid until its next receive or close.
const char * _Nullable VANativeVRDecodeText(VANativeVRDecoder * _Nonnull decoder,
    const VANativeVRPacket * _Nonnull packet, double * _Nonnull start, double * _Nonnull end);

#endif
