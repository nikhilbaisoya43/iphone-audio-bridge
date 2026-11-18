// Audio transport over custom properties on the internal device (replaces the internal
// input IOProc, so no input stream is ever opened and macOS never shows the mic indicator):
//   'pcmo' (read-only)  CFData of raw interleaved Float32 LE drained from ring A
//                       (public device output, 2 ch), up to kPcmoMaxFrames frames per read.
//   'pcmi' (write-only) CFData of mono Float32 LE appended to ring B (public device input).
//                       Overflow is dropped, never blocked on.
// The first successful 'pcmo' read or 'pcmi' write calls EnterPropertyTransport(), which makes
// the internal device refuse IO and its handlers stop touching the rings (see BridgeDevices.cpp).
#pragma once

#include "BridgeDevices.h"

#include <aspl/Device.hpp>

#include <CoreFoundation/CoreFoundation.h>

#include <array>
#include <cstddef>
#include <cstring>
#include <memory>
#include <mutex>

namespace iphoneaudio {

// 'pcmo' = 0x70636D6F, 'pcmi' = 0x70636D69
constexpr AudioObjectPropertySelector kPcmoSelector = 0x70636D6F;
constexpr AudioObjectPropertySelector kPcmiSelector = 0x70636D69;

constexpr std::size_t kPcmoMaxFrames = 4096;
constexpr std::size_t kRingAChannels = 2; // ring A is stereo
constexpr std::size_t kPcmoDrainSamples = kPcmoMaxFrames * kRingAChannels;
constexpr std::size_t kPcmiChunkSamples = 1024; // stack staging for unaligned payloads

// Latency guard on ring A (drained by 'pcmo'). Audio buffered beyond kPcmoStaleFrames
// (500 ms, e.g. left over from before the helper started pulling) is skipped so that only the
// newest kPcmoKeepFrames (100 ms) are returned.
constexpr std::size_t kPcmoStaleFrames = 24000; // 500 ms at 48 kHz
constexpr std::size_t kPcmoKeepFrames = 4800;   // 100 ms at 48 kHz

// ---------------------------------------------------------------------------
// Plain helpers (no CoreFoundation, no locks). Ring must provide the SpscFloatRing API.
// ---------------------------------------------------------------------------

// Drains up to maxFrames frames of `channels` interleaved samples into dst (which must hold
// maxFrames * channels floats). Only whole frames are returned. Returns the sample count.
// Skips stale audio first (see kPcmoStaleFrames).
template <typename Ring>
std::size_t DrainRingFrames(Ring& ring, float* dst, std::size_t maxFrames, std::size_t channels)
{
    ring.trimToNewest(kPcmoStaleFrames * channels, kPcmoKeepFrames * channels, channels);
    return ring.drain(dst, maxFrames * channels, channels);
}

// Appends a payload of raw native Float32 bytes. Returns false (and writes nothing) when
// byteCount is not a multiple of 4. Overflow is dropped: *written reports what fit.
template <typename Ring>
bool PushRingBytes(Ring& ring, const void* bytes, std::size_t byteCount, std::size_t* written)
{
    *written = 0;
    if (byteCount % sizeof(float) != 0) {
        return false;
    }
    if (bytes == nullptr || byteCount == 0) {
        return true;
    }

    const auto* src = static_cast<const unsigned char*>(bytes);
    float chunk[kPcmiChunkSamples];
    std::size_t remaining = byteCount / sizeof(float);

    while (remaining > 0) {
        const std::size_t n = remaining < kPcmiChunkSamples ? remaining : kPcmiChunkSamples;
        // memcpy: the CFData payload alignment is not guaranteed for float access.
        std::memcpy(chunk, src, n * sizeof(float));
        const std::size_t accepted = ring.write(chunk, n);
        *written += accepted;
        if (accepted < n) {
            break; // ring full: drop the rest of the payload
        }
        src += n * sizeof(float);
        remaining -= n;
    }
    return true;
}

// ---------------------------------------------------------------------------
// Property owner. Getters/setters run on HAL non-RT threads and may be concurrent; the
// mutexes below serialize the property side of each ring and nothing else.
// ---------------------------------------------------------------------------
class AudioControl
{
public:
    explicit AudioControl(BridgeDevices devices);

    // Registers 'pcmo' (read-only) and 'pcmi' (write-only) on the internal device.
    // Keep this object alive as long as the devices exist.
    void Register();

    // 'pcmo' getter: returns an owned CFData (possibly empty).
    CFPropertyListRef GetDrained();

    // 'pcmi' getter: always an empty CFData (owned).
    CFPropertyListRef GetEmpty() const;

    // 'pcmi' setter: CFData of Float32 samples. Other types and bad sizes are ignored.
    void SetInput(CFPropertyListRef value);

private:
    BridgeDevices devices_;
    std::mutex drainMutex_; // consumer side of ring A ('pcmo'); also guards drainBuf_
    std::mutex pushMutex_;  // producer side of ring B ('pcmi')

    // Staging for 'pcmo' drains. Preallocated (32 KB) so the getter does not put it on the
    // stack; only touched while drainMutex_ is held.
    std::array<float, kPcmoDrainSamples> drainBuf_{};
};

} // namespace iphoneaudio
