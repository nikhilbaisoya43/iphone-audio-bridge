// Public "iPhone Speaker & Mic" device, hidden "iPhone Bridge (Internal)" device and the
// two loopback rings that connect them.
#pragma once

#include "RingBuffer.h"

#include <aspl/Device.hpp>
#include <aspl/Driver.hpp>
#include <aspl/IORequestHandler.hpp>
#include <aspl/MuteControl.hpp>
#include <aspl/Plugin.hpp>

#include <CoreFoundation/CoreFoundation.h>

#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <memory>

namespace iphoneaudio {

constexpr UInt32 kSampleRate = 48000;

// "1"/"0" value of the flag properties ('conn', 'mius'); the caller owns the string.
inline CFStringRef CreateFlagString(bool on)
{
    return CFStringCreateCopy(kCFAllocatorDefault, on ? CFSTR("1") : CFSTR("0"));
}

constexpr char kPublicDeviceName[] = "iPhone Speaker & Mic";
constexpr char kPublicDeviceManufacturer[] = "Hasslefree";
constexpr char kPublicDeviceUID[] = "com.hasslefree.iphoneaudio.public";
constexpr char kInternalDeviceName[] = "iPhone Bridge (Internal)";
constexpr char kInternalDeviceUID[] = "com.hasslefree.iphoneaudio.internal";

// Ring A: public output (stereo) -> internal input (stereo). ~1.37 s at 48 kHz.
// Ring B: internal output (mono) -> public input (mono).   ~1.37 s at 48 kHz.
using RingA = SpscFloatRing<(1u << 17)>;
using RingB = SpscFloatRing<(1u << 16)>;

struct BridgeRings
{
    RingA toInternal; // ring A
    RingB toPublic;   // ring B

    // mach_absolute_time() of the last OnReadClientInput() on the public device (0 = never).
    // Written on the RT path with a relaxed store; read by the 'mius' property.
    std::atomic<std::uint64_t> lastPublicInputTicks{0};

    // Set by the first 'pcmo' read or 'pcmi' write (AudioProperty.cpp). While true, the
    // internal device refuses IO (GatedInternalDevice::WillDoIOOperationImpl) and its handlers
    // neither consume ring A nor produce into ring B, so the property path is the sole
    // consumer of A and sole producer of B. Cleared by 'conn' = 0.
    std::atomic<bool> propertyTransport{false};

    // Number of internal-device DoIO calls currently running. Maintained by
    // GatedInternalDevice::DoIOOperation (RT thread, seq_cst so it orders against
    // propertyTransport); EnterPropertyTransport() waits for it to reach zero.
    std::atomic<std::uint32_t> internalIOInFlight{0};
};

// Turns the property transport on. Control-thread only (may wait briefly, never RT).
// After this returns, the internal device does no ring access, except for at most one IO
// call that was already past its gate when the flag was raised and was not finished yet
// after the bounded wait (see BridgeDevices.cpp).
void EnterPropertyTransport(BridgeRings& rings);

// Latency guard on ring B (public input). When more than kRingBTrimTriggerSamples are
// buffered before a public input read, the oldest samples are dropped so that only the
// newest kRingBTrimKeepSamples (~60 ms) remain. Consumer-side only.
constexpr std::size_t kRingBTrimTriggerSamples = 9600; // 200 ms, mono
constexpr std::size_t kRingBTrimKeepSamples = 2880;    // 60 ms, mono

// Per-device handler. Reads are cached per IO cycle (keyed by requested timestamp) so that
// several clients reading the same device in one cycle all see the same samples.
class RingIOHandler : public aspl::IORequestHandler
{
public:
    // Public device: writes to ring A (output), reads ring B (input).
    // Internal device: writes ring B (output), reads ring A (input).
    RingIOHandler(std::shared_ptr<BridgeRings> rings,
        bool isPublic,
        std::shared_ptr<aspl::MuteControl> mute);

    void OnReadClientInput(const std::shared_ptr<aspl::Client>& client,
        const std::shared_ptr<aspl::Stream>& stream,
        Float64 zeroTimestamp,
        Float64 timestamp,
        void* bytes,
        UInt32 bytesCount) override;

    void OnProcessMixedOutput(const std::shared_ptr<aspl::Stream>& stream,
        Float64 zeroTimestamp,
        Float64 timestamp,
        Float32* frames,
        UInt32 frameCount,
        UInt32 channelCount) override;

    void OnWriteMixedOutput(const std::shared_ptr<aspl::Stream>& stream,
        Float64 zeroTimestamp,
        Float64 timestamp,
        const void* bytes,
        UInt32 bytesCount) override;

private:
    static constexpr UInt32 kCacheSamples = 8192 * 2; // up to 8192 stereo frames per cycle

    std::shared_ptr<BridgeRings> rings_;
    const bool isPublic_;
    std::shared_ptr<aspl::MuteControl> mute_; // may be null (internal device)

    // Single-cycle read cache (only touched on the device's IO thread).
    bool cacheValid_ = false;
    Float64 cacheTimestamp_ = 0;
    UInt32 cacheBytes_ = 0;
    std::array<float, kCacheSamples> cache_{};
};

// Internal device. Identical to aspl::Device except that it refuses all IO operations while
// BridgeRings::propertyTransport is set, so HAL never runs its ring handlers then. The
// refusal is the libASPL WillDoIOOperationImpl hook; DoIOOperation is wrapped only to count
// in-flight calls for EnterPropertyTransport().
class GatedInternalDevice : public aspl::Device
{
public:
    GatedInternalDevice(std::shared_ptr<const aspl::Context> context,
        const aspl::DeviceParameters& params,
        std::shared_ptr<BridgeRings> rings);

    OSStatus DoIOOperation(AudioObjectID objectID,
        AudioObjectID streamID,
        UInt32 clientID,
        UInt32 operationID,
        UInt32 ioBufferFrameSize,
        const AudioServerPlugInIOCycleInfo* ioCycleInfo,
        void* ioMainBuffer,
        void* ioSecondaryBuffer) override;

protected:
    OSStatus WillDoIOOperationImpl(UInt32 clientID,
        UInt32 operationID,
        Boolean* outWillDo,
        Boolean* outWillDoInPlace) override;

private:
    std::shared_ptr<BridgeRings> rings_;
};

// Owns the device objects and the rings; the public device is NOT added to the plugin here.
struct BridgeDevices
{
    std::shared_ptr<aspl::Device> publicDevice;
    std::shared_ptr<aspl::Device> internalDevice;
    std::shared_ptr<aspl::Stream> publicOutput; // output stream of the public device ('ltcy' target)
    std::shared_ptr<BridgeRings> rings;
};

BridgeDevices CreateBridgeDevices(std::shared_ptr<const aspl::Context> context);

} // namespace iphoneaudio
