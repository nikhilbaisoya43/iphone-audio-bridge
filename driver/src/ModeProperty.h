// Custom properties on the internal device for Auto latency mode:
//   'mius' (read-only) CFString "1" if the public device was read by a client in the last 500 ms.
//   'ltcy' (read/write) CFString integer frame count, applied as the public output stream latency.
#pragma once

#include "BridgeDevices.h"

#include <aspl/Device.hpp>

#include <mach/mach_time.h>

#include <memory>

namespace iphoneaudio {

// 'mius' = 0x6D697573, 'ltcy' = 0x6C746379
constexpr AudioObjectPropertySelector kMiusSelector = 0x6D697573;
constexpr AudioObjectPropertySelector kLtcySelector = 0x6C746379;

// Reported output latency at startup (CALL profile, 100 ms).
constexpr UInt32 kDefaultOutputLatencyFrames = 4800;

// How recent a public-device read must be for 'mius' to report activity.
constexpr double kInputActiveWindowMs = 500.0;

class ModeControl
{
public:
    explicit ModeControl(BridgeDevices devices);

    // Registers 'mius' and 'ltcy' on the internal device. Keep this object alive as long as
    // the devices exist (the plugin bridge holds it).
    void Register();

    // Getters: freshly created CFStrings; caller owns them.
    CFStringRef GetInputActive() const;
    CFStringRef GetLatency() const;

    // Setter: CFString integer frames. Non-numeric or out-of-range values are ignored.
    void SetLatency(CFStringRef value);

private:
    BridgeDevices devices_;
    mach_timebase_info_data_t timebase_{};
    std::uint64_t activeWindowTicks_ = 0;
};

} // namespace iphoneaudio
