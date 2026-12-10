#import "WalavideoAudioRenderQueue.h"
#include <algorithm>
#include <atomic>
#include <cerrno>
#include <cstring>
#include <limits>
#include <memory>
#include <new>
#include <sched.h>
#include <vector>

NS_ASSUME_NONNULL_BEGIN

namespace {
// Published counters separate producer/consumer cache lines. Unsigned distances
// and a power-of-two mask remain correct when the counters eventually wrap.
struct alignas(128) Cursor {
    std::atomic<uint64_t> value{0};
};

class AudioQueue {
public:
    const uint32_t channels;
    const uint32_t capacity;
    /// Samples kept behind the furthest read, so the player can fetch again what
    /// it discarded with a seek. The producer never overwrites them.
    const uint32_t history;
    std::vector<float> samples;
    Cursor read;
    Cursor written;
    std::atomic<int64_t> start{0};
    std::atomic<uint64_t> misses{0};
    std::atomic<OSStatus> failure{noErr};
    // A reset and a consumer copy exclude each other (Dekker, sequentially consistent).
    std::atomic<bool> active{true};
    std::atomic<bool> busy{false};

    AudioQueue(uint32_t channels, uint32_t capacity)
        : channels(channels), capacity(capacity), history(capacity / 2), samples(size_t(channels) * capacity, 0) {}

    /// The oldest offset still stored and protected, for a furthest read `tail`.
    uint64_t oldest(uint64_t tail) const noexcept { return tail > history ? tail - history : 0; }

    uint32_t buffered() const noexcept {
        // Only the producer calls this query: its own written counter is stable
        // while the furthest read only increases and can only free more storage.
        const auto head = written.value.load(std::memory_order_relaxed);
        const auto tail = read.value.load(std::memory_order_acquire);
        return uint32_t(head - oldest(tail));
    }

    void fail(OSStatus status) noexcept {
        OSStatus expected = noErr;
        failure.compare_exchange_strong(expected, status, std::memory_order_relaxed);
    }

    void reset(int64_t frame) noexcept {
        active.store(false, std::memory_order_seq_cst);
        while (busy.load(std::memory_order_seq_cst)) sched_yield();
        read.value.store(0, std::memory_order_relaxed);
        written.value.store(0, std::memory_order_relaxed);
        start.store(frame, std::memory_order_relaxed);
        active.store(true, std::memory_order_seq_cst);
    }

    OSStatus enqueue(const AudioBufferList *input, uint32_t frames) noexcept {
        if (const auto error = failure.load(std::memory_order_relaxed); error != noErr) return error;
        if (input->mNumberBuffers != channels || frames > capacity - buffered()) return kAudio_ParamError;
        for (uint32_t channel = 0; channel < channels; ++channel) {
            const auto &buffer = input->mBuffers[channel];
            if (buffer.mNumberChannels != 1 || !buffer.mData ||
                uint64_t(buffer.mDataByteSize) < uint64_t(frames) * sizeof(float)) return kAudio_ParamError;
        }
        const auto head = written.value.load(std::memory_order_relaxed);
        const auto first = uint32_t(head & (capacity - 1));
        const auto split = std::min(frames, capacity - first);
        for (uint32_t channel = 0; channel < channels; ++channel) {
            auto destination = samples.data() + size_t(channel) * capacity;
            const auto source = static_cast<const float *>(input->mBuffers[channel].mData);
            std::memcpy(destination + first, source, size_t(split) * sizeof(float));
            std::memcpy(destination, source + split, size_t(frames - split) * sizeof(float));
        }
        written.value.store(head + frames, std::memory_order_release);
        return noErr;
    }

    static void silence(AudioBufferList *output) noexcept CA_REALTIME_API {
        for (uint32_t index = 0; index < output->mNumberBuffers; ++index) {
            if (output->mBuffers[index].mData) {
                std::memset(output->mBuffers[index].mData, 0, output->mBuffers[index].mDataByteSize);
            }
        }
    }

    /// The samples queued for exactly `frame`, from the protected history or ahead
    /// of the furthest read; missing samples output silence and increase the miss count.
    void pull(int64_t frame, AudioBufferList *output, uint32_t frames, bool interleaved) noexcept CA_REALTIME_API {
        const auto bufferCount = interleaved ? 1u : channels;
        const auto perBuffer = interleaved ? uint64_t(frames) * channels : uint64_t(frames);
        bool valid = output->mNumberBuffers == bufferCount;
        for (uint32_t index = 0; valid && index < bufferCount; ++index) {
            const auto &buffer = output->mBuffers[index];
            valid = buffer.mData && buffer.mNumberChannels == (interleaved ? channels : 1) &&
                uint64_t(buffer.mDataByteSize) >= perBuffer * sizeof(float);
        }
        if (!valid) {
            silence(output);
            fail(kAudio_ParamError);
            return;
        }
        busy.store(true, std::memory_order_seq_cst);
        bool copied = false;
        if (active.load(std::memory_order_seq_cst)) {
            const auto furthest = read.value.load(std::memory_order_relaxed);
            const auto head = written.value.load(std::memory_order_acquire);
            const auto offset = frame - start.load(std::memory_order_relaxed);
            if (offset >= 0 && uint64_t(offset) >= oldest(furthest) && uint64_t(offset) + frames <= head) {
                const auto tail = uint64_t(offset);
                const auto first = uint32_t(tail & (capacity - 1));
                const auto split = std::min(frames, capacity - first);
                for (uint32_t channel = 0; channel < channels; ++channel) {
                    const auto source = samples.data() + size_t(channel) * capacity;
                    if (interleaved) {
                        auto destination = static_cast<float *>(output->mBuffers[0].mData);
                        for (uint32_t index = 0; index < frames; ++index) {
                            const auto position = index < split ? first + index : index - split;
                            destination[size_t(index) * channels + channel] = source[position];
                        }
                    } else {
                        auto destination = static_cast<float *>(output->mBuffers[channel].mData);
                        std::memcpy(destination, source + first, size_t(split) * sizeof(float));
                        std::memcpy(destination + split, source, size_t(frames - split) * sizeof(float));
                    }
                }
                read.value.store(std::max(furthest, tail + frames), std::memory_order_release);
                copied = true;
            }
        }
        if (!copied) {
            silence(output);
            misses.fetch_add(1, std::memory_order_relaxed);
        }
        busy.store(false, std::memory_order_release);
    }
};
static_assert(std::atomic<uint64_t>::is_always_lock_free);
static_assert(std::atomic<int64_t>::is_always_lock_free);
static_assert(std::atomic<bool>::is_always_lock_free);
static_assert(std::atomic<OSStatus>::is_always_lock_free);

struct TapState {
    std::shared_ptr<AudioQueue> queue;
    bool interleaved = false;
};

void tapInit(MTAudioProcessingTapRef, void * _Nullable clientInfo, void * _Nullable * _Nonnull storage) {
    *storage = clientInfo;
}

void tapFinalize(MTAudioProcessingTapRef tap) {
    delete static_cast<TapState *>(MTAudioProcessingTapGetStorage(tap));
}

void tapPrepare(MTAudioProcessingTapRef tap, CMItemCount, const AudioStreamBasicDescription *format) {
    auto state = static_cast<TapState *>(MTAudioProcessingTapGetStorage(tap));
    if (format->mFormatID != kAudioFormatLinearPCM || !(format->mFormatFlags & kAudioFormatFlagIsFloat) ||
        format->mBitsPerChannel != 32 || format->mSampleRate != 48'000 ||
        format->mChannelsPerFrame != state->queue->channels) {
        state->queue->fail(kAudioUnitErr_FormatNotSupported);
        return;
    }
    state->interleaved = !(format->mFormatFlags & kAudioFormatFlagIsNonInterleaved);
}

void tapUnprepare(MTAudioProcessingTapRef) {}

/// Besides the queue's realtime pull, this calls only the two MediaToolbox
/// functions a tap's process callback is defined to call.
void tapProcess(MTAudioProcessingTapRef tap, CMItemCount count, MTAudioProcessingTapFlags,
                AudioBufferList *buffers, CMItemCount *framesOut, MTAudioProcessingTapFlags *flagsOut) {
    auto state = static_cast<TapState *>(MTAudioProcessingTapGetStorage(tap));
    CMTimeRange range = kCMTimeRangeZero;
    const auto status = MTAudioProcessingTapGetSourceAudio(tap, count, buffers, flagsOut, &range, framesOut);
    if (status != noErr || state->queue->failure.load(std::memory_order_relaxed) != noErr) {
        if (status != noErr) state->queue->fail(status);
        *framesOut = 0;
        *flagsOut |= kMTAudioProcessingTapFlag_EndOfStream;
        return;
    }
    if (!(range.start.flags & kCMTimeFlags_Valid) || range.start.timescale <= 0 || *framesOut <= 0) {
        for (uint32_t i = 0; i < buffers->mNumberBuffers; ++i) {
            if (buffers->mBuffers[i].mData) std::memset(buffers->mBuffers[i].mData, 0, buffers->mBuffers[i].mDataByteSize);
        }
        return;
    }
    // The player's time in 48 kHz frames, rounded half away from zero.
    const auto scaled = __int128(range.start.value) * 48'000;
    const auto half = __int128(range.start.timescale) / 2;
    const auto frame = int64_t((scaled + (scaled < 0 ? -half : half)) / range.start.timescale);
    state->queue->pull(frame, buffers, uint32_t(*framesOut), state->interleaved);
}
}

@implementation WalavideoAudioRenderQueue {
    std::shared_ptr<AudioQueue> _queue;
}

- (nullable instancetype)initWithChannelCount:(AVAudioChannelCount)channels
                               capacityFrames:(AVAudioFrameCount)capacityFrames
                                        error:(NSError * _Nullable * _Nullable)error {
    self = [super init];
    if (!self) return nil;
    if (!channels || capacityFrames == 0 || (capacityFrames & (capacityFrames - 1)) != 0 ||
        size_t(channels) > std::numeric_limits<size_t>::max() / capacityFrames / sizeof(float)) {
        if (error) *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:kAudio_ParamError userInfo:nil];
        return nil;
    }
    try {
        _queue = std::make_shared<AudioQueue>(channels, capacityFrames);
    } catch (const std::bad_alloc &) {
        if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOMEM userInfo:nil];
        return nil;
    }
    return self;
}

- (AVAudioFrameCount)capacityFrames { return _queue->capacity; }
- (AVAudioFrameCount)bufferedFrames { return _queue->buffered(); }
- (int64_t)readFrame {
    return _queue->start.load(std::memory_order_relaxed) + int64_t(_queue->read.value.load(std::memory_order_acquire));
}
- (int64_t)earliestFrame {
    return _queue->start.load(std::memory_order_relaxed)
        + int64_t(_queue->oldest(_queue->read.value.load(std::memory_order_acquire)));
}
- (int64_t)writeFrame {
    return _queue->start.load(std::memory_order_relaxed) + int64_t(_queue->written.value.load(std::memory_order_relaxed));
}
- (uint64_t)missCount { return _queue->misses.load(std::memory_order_relaxed); }
- (OSStatus)errorStatus { return _queue->failure.load(std::memory_order_relaxed); }
- (void)recordError:(OSStatus)status { _queue->fail(status); }
- (void)resetToFrame:(int64_t)frame { _queue->reset(frame); }

- (OSStatus)enqueueBuffer:(AVAudioPCMBuffer *)buffer {
    if (buffer.format.commonFormat != AVAudioPCMFormatFloat32 || buffer.format.isInterleaved ||
        buffer.format.sampleRate != 48'000 || buffer.format.channelCount != _queue->channels) {
        return kAudioUnitErr_FormatNotSupported;
    }
    return _queue->enqueue(buffer.audioBufferList, buffer.frameLength);
}

- (nullable MTAudioProcessingTapRef)makeTapWithError:(NSError * _Nullable * _Nullable)error {
    auto state = new (std::nothrow) TapState{_queue};
    if (!state) {
        if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOMEM userInfo:nil];
        return nullptr;
    }
    MTAudioProcessingTapCallbacks callbacks = {
        .version = kMTAudioProcessingTapCallbacksVersion_0, .clientInfo = state,
        .init = tapInit, .finalize = tapFinalize, .prepare = tapPrepare,
        .unprepare = tapUnprepare, .process = tapProcess};
    MTAudioProcessingTapRef tap = nullptr;
    const auto status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
        kMTAudioProcessingTapCreationFlag_PreEffects, &tap);
    if (status != noErr || !tap) {
        delete state;
        if (error) *error = [NSError errorWithDomain:NSOSStatusErrorDomain
                                                code:status == noErr ? kAudioUnitErr_FailedInitialization : status
                                            userInfo:nil];
        return nullptr;
    }
    return tap;
}
@end
NS_ASSUME_NONNULL_END
