// Lock-free single-producer / single-consumer ring that carries audio from the
// hidden sink device (writer) to the Enhanced Microphone device (reader).
//
// Both devices run in the same process (coreaudiod) and are clocked from the
// host clock at the same nominal rate, so no drift correction is needed. The
// reader maps its own input sample time onto ring positions and keeps a small
// target latency (reader buffer + last writer buffer).
//
// Rules:
//  - underrun          -> silence for the missing part, then re-prime
//  - too far behind    -> skip to the newest data (drop the oldest samples)
//  - sink idle > 100ms -> silence
// No allocations and no locks; all methods are realtime safe.

#pragma once

#include <mach/mach_time.h>

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <cstring>

class LoopbackRing
{
public:
    static constexpr uint32_t kChannels = 2;
    static constexpr uint32_t kCapacity = 1u << 16; // frames, ~1.37 s at 48 kHz
    static constexpr uint64_t kStaleNanos = 100'000'000; // 100 ms

    LoopbackRing()
    {
        mach_timebase_info_data_t tb;
        mach_timebase_info(&tb);
        staleTicks_ = kStaleNanos * tb.denom / tb.numer;
    }

    // Writer side: sink IO thread. `frames` is interleaved stereo Float32.
    void Write(const float* frames, uint32_t count)
    {
        uint64_t w = writePos_.load(std::memory_order_relaxed);
        if (count > kCapacity) { // keep only the newest kCapacity frames
            frames += uint64_t(count - kCapacity) * kChannels;
            w += count - kCapacity;
            count = kCapacity;
        }
        CopyIn(w, frames, count);
        writePos_.store(w + count, std::memory_order_release);
        lastWriteFrames_.store(count, std::memory_order_relaxed);
        lastWriteHost_.store(mach_absolute_time(), std::memory_order_release);
    }

    // Reader side: mic IO thread. `sampleTime` is the device input sample time
    // of the first requested frame; `out` is interleaved stereo Float32.
    void Read(int64_t sampleTime, float* out, uint32_t count)
    {
        const uint64_t lastHost = lastWriteHost_.load(std::memory_order_acquire);
        const int64_t w = int64_t(writePos_.load(std::memory_order_acquire));

        if (lastHost == 0 || mach_absolute_time() - lastHost > staleTicks_) {
            Unprime();
            Silence(out, count);
            return;
        }

        const int64_t writerFrames = lastWriteFrames_.load(std::memory_order_relaxed);
        const int64_t target = int64_t(count) + writerFrames;
        if (w < target) { // not enough audio written yet
            Unprime();
            Silence(out, count);
            return;
        }

        if (!primed_) {
            if (!marked_) {
                primeMark_ = w;
                marked_ = true;
            }
            if (w - primeMark_ < target) { // wait for enough fresh data
                Silence(out, count);
                return;
            }
            offset_ = (w - target) - sampleTime;
            primed_ = true;
        }

        int64_t pos = sampleTime + offset_;
        int64_t avail = w - pos;

        // Too far behind (or overrun): drop the oldest samples.
        if (avail > 2 * target || avail > int64_t(kCapacity) - writerFrames) {
            offset_ = (w - target) - sampleTime;
            pos = w - target;
            avail = target;
        }

        if (avail < int64_t(count)) { // underrun: never output stale audio
            const uint32_t have = uint32_t(std::clamp<int64_t>(avail, 0, count));
            if (have > 0) {
                CopyOut(uint64_t(pos), out, have);
            }
            Silence(out + uint64_t(have) * kChannels, count - have);
            Unprime();
            return;
        }

        CopyOut(uint64_t(pos), out, count);
    }

    // Reader side: call before the mic starts IO.
    void ResetReader()
    {
        Unprime();
    }

private:
    void Unprime()
    {
        primed_ = false;
        marked_ = false;
    }

    static void Silence(float* out, uint32_t count)
    {
        std::memset(out, 0, size_t(count) * kChannels * sizeof(float));
    }

    void CopyIn(uint64_t pos, const float* src, uint32_t count)
    {
        const uint32_t start = uint32_t(pos & (kCapacity - 1));
        const uint32_t first = std::min(count, kCapacity - start);
        std::memcpy(&data_[start * kChannels], src, size_t(first) * kChannels * sizeof(float));
        std::memcpy(&data_[0], src + size_t(first) * kChannels,
            size_t(count - first) * kChannels * sizeof(float));
    }

    void CopyOut(uint64_t pos, float* dst, uint32_t count) const
    {
        const uint32_t start = uint32_t(pos & (kCapacity - 1));
        const uint32_t first = std::min(count, kCapacity - start);
        std::memcpy(dst, &data_[start * kChannels], size_t(first) * kChannels * sizeof(float));
        std::memcpy(dst + size_t(first) * kChannels, &data_[0],
            size_t(count - first) * kChannels * sizeof(float));
    }

    float data_[kCapacity * kChannels] = {};

    // Shared between writer and reader.
    std::atomic<uint64_t> writePos_{0};
    std::atomic<uint64_t> lastWriteHost_{0};
    std::atomic<uint32_t> lastWriteFrames_{0};

    // Reader-only state.
    bool primed_ = false;
    bool marked_ = false;
    int64_t primeMark_ = 0;
    int64_t offset_ = 0;

    uint64_t staleTicks_ = 0;
};
