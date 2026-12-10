// Standalone native diagnostic, not linked into the app. Including the native
// implementation permits deterministic concurrent producer/consumer tests of
// the positioned pull, its kept history and resets.
// Build: clang++ -std=c++20 -fobjc-arc -O2 -fsanitize=thread -framework AVFAudio
//        -framework MediaToolbox -framework CoreMedia -framework AudioToolbox -framework Foundation
#include "../../App/Audio/WalavideoAudioRenderQueue.mm"
#include <array>
#include <chrono>
#include <cstdlib>
#include <iostream>
#include <thread>

struct PlanarBlock {
    std::array<std::array<float, 512>, 2> samples{};
    AudioBufferList *buffers;
    explicit PlanarBlock(uint32_t frames) {
        buffers = static_cast<AudioBufferList *>(std::calloc(1, offsetof(AudioBufferList, mBuffers) + 2 * sizeof(AudioBuffer)));
        if (!buffers) throw std::bad_alloc();
        buffers->mNumberBuffers = 2;
        for (uint32_t channel = 0; channel < 2; ++channel)
            buffers->mBuffers[channel] = {1, frames * 4, samples[channel].data()};
    }
    PlanarBlock(const PlanarBlock &) = delete;
    ~PlanarBlock() { std::free(buffers); }
    AudioBufferList *list() { return buffers; }
};

static float sample(int64_t frame, uint32_t channel) {
    return float(frame & 65535) / 65536 + float(channel) * 0.25f;
}

int main() {
    constexpr int64_t origin = 1'000'000;
    constexpr int64_t total = 1 << 20;
    AudioQueue queue(2, 1024);
    queue.reset(origin);
    std::atomic<bool> valid{true};
    std::atomic<int64_t> produced{origin};
    std::jthread producer([&] {
        PlanarBlock block(64);
        for (int64_t frame = origin; frame < origin + total; frame += 64) {
            // Test harness waiting only; the player's consumer never waits.
            while (queue.capacity - queue.buffered() < 64) std::this_thread::yield();
            for (uint32_t channel = 0; channel < 2; ++channel)
                for (uint32_t i = 0; i < 64; ++i) block.samples[channel][i] = sample(frame + i, channel);
            if (queue.enqueue(block.list(), 64) != noErr) valid.store(false);
            produced.store(frame + 64, std::memory_order_release);
        }
    });
    std::jthread consumer([&] {
        PlanarBlock block(512);
        int64_t frame = origin;
        uint64_t pulls = 0;
        while (frame < origin + total) {
            const auto frames = uint32_t(std::min<int64_t>(pulls % 3 == 0 ? 320 : 128, origin + total - frame));
            while (produced.load(std::memory_order_acquire) < frame + frames) std::this_thread::yield();
            const auto misses = queue.misses.load();
            queue.pull(frame, block.list(), frames, false);
            if (queue.misses.load() != misses) { valid.store(false); break; }
            for (uint32_t channel = 0; channel < 2; ++channel)
                for (uint32_t i = 0; i < frames; ++i)
                    if (block.samples[channel][i] != sample(frame + i, channel)) valid.store(false);
            // Every eighth pull, fetch the kept history again as after a seek in place.
            frame += (++pulls % 8 == 0) ? -int64_t(queue.history / 2) + frames : frames;
        }
    });
    producer.join();
    consumer.join();
    if (!valid.load() || queue.failure.load() != noErr) return 1;
    std::cout << "SPSC: " << total << " stereo frames exact, variable pulls, history re-fetch, no misses\n";

    // A reset waits for an outstanding copy; samples from before it never reach the consumer.
    std::atomic<bool> stop{false};
    std::jthread puller([&] {
        PlanarBlock block(256);
        while (!stop.load()) {
            queue.pull(0, block.list(), 256, false);
            for (uint32_t i = 0; i < 256; ++i) if (block.samples[0][i] != 0 && block.samples[0][i] != sample(i, 0)) valid.store(false);
        }
    });
    PlanarBlock input(256);
    for (int round = 0; round < 10'000; ++round) {
        queue.reset(round % 2 ? 0 : 1 << 30);
        for (uint32_t channel = 0; channel < 2; ++channel)
            for (uint32_t frame = 0; frame < 256; ++frame) input.samples[channel][frame] = round % 2 ? sample(frame, channel) : 7;
        if (queue.enqueue(input.list(), 256) != noErr) return 2;
    }
    stop.store(true);
    puller.join();
    if (!valid.load()) return 3;
    std::cout << "Reset: 10000 resets during concurrent pulls, no stale samples\n";

    queue.reset(0);
    PlanarBlock output(256);
    std::vector<double> times(50000);
    int64_t frame = 0;
    for (auto &time : times) {
        if (queue.enqueue(input.list(), 256) != noErr) return 4;
        const auto start = std::chrono::steady_clock::now();
        queue.pull(frame, output.list(), 256, false);
        time = std::chrono::duration<double, std::micro>(std::chrono::steady_clock::now() - start).count();
        frame += 256;
        asm volatile("" : : "r"(output.samples.data()) : "memory");
    }
    std::sort(times.begin(), times.end());
    double sum = 0;
    for (auto time : times) sum += time;
    std::cout << "Native 2ch/256-frame pull: mean " << sum / times.size()
              << " us; p99 " << times[times.size() * 99 / 100] << " us; max " << times.back() << " us\n";
}
