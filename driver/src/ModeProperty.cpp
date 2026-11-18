#include "ModeProperty.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>

namespace iphoneaudio {

namespace {

// Upper bound for 'ltcy' (about 10 s at 48 kHz). Anything larger is rejected.
constexpr long kMaxLatencyFrames = 480000;

} // namespace

ModeControl::ModeControl(BridgeDevices devices)
    : devices_(std::move(devices))
{
    mach_timebase_info(&timebase_);
    // ticks = ns * denom / numer; computed once so the getter does no division by time base.
    activeWindowTicks_ = static_cast<std::uint64_t>(kInputActiveWindowMs * 1e6) *
                         timebase_.denom / timebase_.numer;
}

void ModeControl::Register()
{
    devices_.internalDevice->RegisterCustomProperty(
        kMiusSelector, *this, &ModeControl::GetInputActive);
    devices_.internalDevice->RegisterCustomProperty(
        kLtcySelector, *this, &ModeControl::GetLatency, &ModeControl::SetLatency);
}

CFStringRef ModeControl::GetInputActive() const
{
    const std::uint64_t last = devices_.rings->lastPublicInputTicks.load(std::memory_order_relaxed);
    bool active = false;
    if (last != 0) {
        const std::uint64_t now = mach_absolute_time();
        const std::uint64_t elapsed = now >= last ? now - last : 0;
        active = elapsed < activeWindowTicks_;
    }
    return CFStringCreateCopy(kCFAllocatorDefault, active ? CFSTR("1") : CFSTR("0"));
}

CFStringRef ModeControl::GetLatency() const
{
    char buf[32];
    std::snprintf(buf, sizeof(buf), "%u", static_cast<unsigned>(devices_.publicOutput->GetLatency()));
    return CFStringCreateWithCString(kCFAllocatorDefault, buf, kCFStringEncodingUTF8);
}

void ModeControl::SetLatency(CFStringRef value)
{
    if (value == nullptr) {
        return;
    }

    const CFIndex length = CFStringGetLength(value);
    if (length <= 0 || length > 16) {
        return;
    }
    char buf[32];
    if (!CFStringGetCString(value, buf, sizeof(buf), kCFStringEncodingUTF8)) {
        return;
    }

    char* end = nullptr;
    const long frames = std::strtol(buf, &end, 10);
    if (end == buf || *end != '\0' || frames < 0 || frames > kMaxLatencyFrames) {
        return;
    }

    // Async: HAL applies it on its own thread, and the getter returns the new value afterwards.
    devices_.publicOutput->SetLatencyAsync(static_cast<UInt32>(frames));
}

} // namespace iphoneaudio
