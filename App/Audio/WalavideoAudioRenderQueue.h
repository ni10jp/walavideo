#import <AVFAudio/AVFAudio.h>
#import <MediaToolbox/MediaToolbox.h>

NS_ASSUME_NONNULL_BEGIN

/// Positioned 48 kHz PCM between one non-realtime producer and one realtime
/// consumer: an MTAudioProcessingTap that asks for the player's own time. The
/// consumer copies only the samples queued for exactly that time; otherwise it
/// outputs silence and counts the miss. No second writer is permitted.
@interface WalavideoAudioRenderQueue : NSObject
- (nullable instancetype)initWithChannelCount:(AVAudioChannelCount)channels
                               capacityFrames:(AVAudioFrameCount)capacityFrames
                                        error:(NSError * _Nullable * _Nullable)error NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@property(nonatomic, readonly) AVAudioFrameCount capacityFrames;
/// Stored frames, including the kept history; the producer's measure of space.
@property(nonatomic, readonly) AVAudioFrameCount bufferedFrames;
/// The frame after the furthest sample the consumer has read.
@property(nonatomic, readonly) int64_t readFrame;
/// The earliest frame the consumer may still read: half the capacity is kept
/// behind the furthest read for the player's own re-fetch after a seek.
@property(nonatomic, readonly) int64_t earliestFrame;
/// The timeline frame the next enqueued sample belongs to.
@property(nonatomic, readonly) int64_t writeFrame;
/// Increases each time the consumer outputs silence for want of samples.
@property(nonatomic, readonly) uint64_t missCount;
@property(nonatomic, readonly) OSStatus errorStatus;
/// Producer only. Waits for an outstanding consumer copy, then empties the queue.
- (void)resetToFrame:(int64_t)frame NS_SWIFT_NAME(reset(to:));
- (OSStatus)enqueueBuffer:(AVAudioPCMBuffer *)buffer NS_SWIFT_NAME(enqueue(_:));
- (void)recordError:(OSStatus)status;
/// A pre-effects tap for a 48 kHz Float32 track with this queue's channel count.
/// The tap keeps the queue's storage alive until MediaToolbox finalizes it.
- (nullable MTAudioProcessingTapRef)makeTapWithError:(NSError * _Nullable * _Nullable)error CF_RETURNS_RETAINED;
@end

NS_ASSUME_NONNULL_END
