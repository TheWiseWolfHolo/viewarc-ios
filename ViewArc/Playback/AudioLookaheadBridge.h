#ifndef VIEWARC_AUDIO_LOOKAHEAD_BRIDGE_H
#define VIEWARC_AUDIO_LOOKAHEAD_BRIDGE_H

#include <stdint.h>

typedef struct VAAudioLookahead VAAudioLookahead;
typedef int32_t (*VAAudioCacheRead)(void * _Nonnull context, int64_t offset, uint8_t * _Nonnull bytes, int32_t length);
typedef int64_t (*VAAudioCacheLength)(void * _Nonnull context);
typedef int32_t (*VAAudioCacheCancelled)(void * _Nonnull context);

VAAudioLookahead * _Nullable VAAudioLookaheadOpen(void * _Nonnull context, VAAudioCacheRead _Nonnull read,
                                                VAAudioCacheLength _Nonnull length, VAAudioCacheCancelled _Nonnull cancelled,
                                                int32_t streamIndex, double startTime, int32_t * _Nonnull error);

// The returned PCM is valid until the next read or close. A return of zero is EOF.
int32_t VAAudioLookaheadRead(VAAudioLookahead * _Nonnull decoder, const uint8_t * _Nullable * _Nonnull bytes,
                            double * _Nonnull startPTS);
void VAAudioLookaheadClose(VAAudioLookahead * _Nullable decoder);

#ifdef __OBJC__
#import <AVFoundation/AVFoundation.h>

BOOL VAStartDubbingOutput(AVAudioEngine * _Nonnull engine, AVAudioPlayerNode * _Nonnull node,
                          AVAudioFormat * _Nonnull format);
BOOL VAScheduleDubbingAudio(AVAudioEngine * _Nonnull engine, AVAudioPlayerNode * _Nonnull node,
                            AVAudioPCMBuffer * _Nonnull buffer, void (^ _Nonnull completion)(void));
#endif

#endif
