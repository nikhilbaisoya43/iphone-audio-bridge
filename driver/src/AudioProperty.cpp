#include "AudioProperty.h"

#include <array>
#include <functional>

namespace iphoneaudio {

namespace {

constexpr std::size_t kDrainSamples = kPcmoMaxFrames * kRingAChannels;

} // namespace

AudioControl::AudioControl(BridgeDevices devices)
    : devices_(std::move(devices))
{
}

void AudioControl::Register()
{
    // 'pcmo': getter only, so the HAL reports it as not settable.
    devices_.internalDevice->RegisterCustomProperty(
        kPcmoSelector,
        std::function<CFPropertyListRef()>([this] { return GetDrained(); }),
        std::function<void(CFPropertyListRef)>{});

    // 'pcmi': setter with a getter that returns an empty CFData.
    devices_.internalDevice->RegisterCustomProperty(
        kPcmiSelector,
        std::function<CFPropertyListRef()>([this] { return GetEmpty(); }),
        std::function<void(CFPropertyListRef)>([this](CFPropertyListRef value) { SetInput(value); }));
}

CFPropertyListRef AudioControl::GetDrained()
{
    // Stack buffer: 32 KB, on a HAL non-RT thread. The CFData copy is made after the lock
    // is released, so the allocation is never on the ring's critical section.
    std::array<float, kDrainSamples> buf{};
    std::size_t samples = 0;
    {
        std::lock_guard<std::mutex> lock(drainMutex_);
        samples = DrainRingFrames(devices_.rings->toInternal, buf.data(), kPcmoMaxFrames, kRingAChannels);
        devices_.rings->propertyTransport.store(true, std::memory_order_release);
    }

    CFDataRef data = CFDataCreate(kCFAllocatorDefault,
        reinterpret_cast<const UInt8*>(buf.data()),
        static_cast<CFIndex>(samples * sizeof(float)));
    if (data == nullptr) {
        data = CFDataCreate(kCFAllocatorDefault, nullptr, 0);
    }
    return data;
}

CFPropertyListRef AudioControl::GetEmpty() const
{
    return CFDataCreate(kCFAllocatorDefault, nullptr, 0);
}

void AudioControl::SetInput(CFPropertyListRef value)
{
    if (value == nullptr || CFGetTypeID(value) != CFDataGetTypeID()) {
        return;
    }

    const auto data = static_cast<CFDataRef>(value);
    const CFIndex length = CFDataGetLength(data);
    if (length < 0) {
        return;
    }

    std::size_t written = 0;
    {
        std::lock_guard<std::mutex> lock(pushMutex_);
        // Size validation happens inside; a rejected (non-multiple-of-4) payload does not
        // switch the transport on.
        if (!PushRingBytes(devices_.rings->toPublic,
                CFDataGetBytePtr(data), static_cast<std::size_t>(length), &written)) {
            return;
        }
        devices_.rings->propertyTransport.store(true, std::memory_order_release);
    }
}

} // namespace iphoneaudio
