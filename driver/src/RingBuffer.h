// Lock-free single-producer / single-consumer ring of interleaved Float32 samples.
//
// Threading contract:
//   - write() is called only by the producer IO thread.
//   - read() and requestClear()-consumption happen only on the consumer IO thread.
//   - requestClear() may be called from any thread (control path); it only sets a flag
//     which the consumer honours at the start of its next read(), so the consumer is the
//     sole writer of the read index and SPSC invariants hold.
//
// Realtime-safe: no allocation, no locks, no syscalls.
#pragma once

#include <atomic>
#include <cstddef>
#include <cstring>

namespace iphoneaudio {

template <std::size_t CapacityPow2>
class SpscFloatRing
{
    static_assert(CapacityPow2 >= 2 && (CapacityPow2 & (CapacityPow2 - 1)) == 0,
        "capacity must be a power of two");

public:
    static constexpr std::size_t Capacity = CapacityPow2;

    // Producer side. Writes as many samples as fit; the rest (newest) are dropped.
    // Returns the number of samples actually written.
    std::size_t write(const float* src, std::size_t count) noexcept
    {
        const std::size_t w = writeIdx_.load(std::memory_order_relaxed);
        const std::size_t r = readIdx_.load(std::memory_order_acquire);
        const std::size_t freeSpace = Capacity - (w - r);
        const std::size_t n = count < freeSpace ? count : freeSpace;

        for (std::size_t i = 0; i < n; ++i) {
            buffer_[(w + i) & kMask] = src[i];
        }

        writeIdx_.store(w + n, std::memory_order_release);
        return n;
    }

    // Consumer side. Fills dst with up to count samples; any shortfall (underrun) is
    // zero-filled. Returns the number of real (non-zero-filled) samples.
    std::size_t read(float* dst, std::size_t count) noexcept
    {
        if (clearPending_.exchange(false, std::memory_order_acquire)) {
            // Drop everything buffered so far: consumer advances its own read index.
            readIdx_.store(writeIdx_.load(std::memory_order_acquire),
                std::memory_order_release);
        }

        const std::size_t r = readIdx_.load(std::memory_order_relaxed);
        const std::size_t w = writeIdx_.load(std::memory_order_acquire);
        const std::size_t available = w - r;
        const std::size_t n = count < available ? count : available;

        for (std::size_t i = 0; i < n; ++i) {
            dst[i] = buffer_[(r + i) & kMask];
        }
        if (n < count) {
            std::memset(dst + n, 0, (count - n) * sizeof(float));
        }

        readIdx_.store(r + n, std::memory_order_release);
        return n;
    }

    // Consumer side for the property path (not the IO path): copies up to maxCount samples
    // that are buffered, rounded down to a multiple of align, WITHOUT zero-filling.
    // Honours a pending requestClear() like read(). Returns the number of samples copied.
    // Only one consumer may call read() or drain(), and only while the other side is idle.
    std::size_t drain(float* dst, std::size_t maxCount, std::size_t align) noexcept
    {
        if (align == 0) {
            align = 1;
        }
        if (clearPending_.exchange(false, std::memory_order_acquire)) {
            readIdx_.store(writeIdx_.load(std::memory_order_acquire), std::memory_order_release);
        }

        const std::size_t r = readIdx_.load(std::memory_order_acquire);
        const std::size_t w = writeIdx_.load(std::memory_order_acquire);
        std::size_t n = w - r;
        if (n > maxCount) {
            n = maxCount;
        }
        n -= n % align;

        for (std::size_t i = 0; i < n; ++i) {
            dst[i] = buffer_[(r + i) & kMask];
        }

        readIdx_.store(r + n, std::memory_order_release);
        return n;
    }

    // Control thread: schedule a flush of all buffered samples on the next read().
    void requestClear() noexcept
    {
        clearPending_.store(true, std::memory_order_release);
    }

private:
    static constexpr std::size_t kMask = CapacityPow2 - 1;

    alignas(64) std::atomic<std::size_t> writeIdx_{0};
    alignas(64) std::atomic<std::size_t> readIdx_{0};
    alignas(64) std::atomic<bool> clearPending_{false};
    float buffer_[CapacityPow2]{};
};

} // namespace iphoneaudio
