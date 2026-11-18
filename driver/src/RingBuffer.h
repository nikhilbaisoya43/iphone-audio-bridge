// Lock-free single-producer / single-consumer ring of interleaved Float32 samples.
//
// Threading contract:
//   - write() is called only by the producer IO thread.
//   - read(), drain() and trimToNewest() happen only on the consumer side (the one thread
//     that moves readIdx_).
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
        applyPendingClear();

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
        applyPendingClear();

        const std::size_t r = readIdx_.load(std::memory_order_relaxed);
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

    // Consumer side, latency guard. If more than triggerCount samples are buffered, skips
    // the oldest ones so that the newest keepCount samples remain (keepCount is rounded down
    // to a multiple of align, so frames stay whole). Does nothing otherwise.
    // Returns the number of samples skipped (0 when no trim happened).
    // Only the consumer may call this; it writes readIdx_ like read() does.
    std::size_t trimToNewest(std::size_t triggerCount, std::size_t keepCount, std::size_t align) noexcept
    {
        if (align == 0) {
            align = 1;
        }
        applyPendingClear();

        const std::size_t r = readIdx_.load(std::memory_order_relaxed);
        const std::size_t w = writeIdx_.load(std::memory_order_acquire);
        const std::size_t fill = w - r;
        if (fill <= triggerCount) {
            return 0;
        }

        std::size_t keep = keepCount < fill ? keepCount : fill;
        keep -= keep % align;
        const std::size_t skip = fill - keep;

        readIdx_.store(r + skip, std::memory_order_release);
        trims_.fetch_add(1, std::memory_order_relaxed);
        return skip;
    }

    // Number of trimToNewest() calls that actually skipped samples since construction.
    std::size_t trimCount() const noexcept
    {
        return trims_.load(std::memory_order_relaxed);
    }

    // Control thread: schedule a flush of all buffered samples on the next read().
    void requestClear() noexcept
    {
        clearPending_.store(true, std::memory_order_release);
    }

private:
    static constexpr std::size_t kMask = CapacityPow2 - 1;

    // Consumer side: performs a requestClear() by moving the read index to the write index.
    void applyPendingClear() noexcept
    {
        if (clearPending_.exchange(false, std::memory_order_acquire)) {
            readIdx_.store(writeIdx_.load(std::memory_order_acquire), std::memory_order_release);
        }
    }

    alignas(64) std::atomic<std::size_t> writeIdx_{0};
    alignas(64) std::atomic<std::size_t> readIdx_{0};
    alignas(64) std::atomic<bool> clearPending_{false};
    alignas(64) std::atomic<std::size_t> trims_{0};
    float buffer_[CapacityPow2]{};
};

} // namespace iphoneaudio
