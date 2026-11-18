#include "AudioProperty.h"

#include <functional>

namespace iphoneaudio {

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
    // Control thread (HAL non-RT). The drain buffer is a member, so the copy into CFData must
    // finish before drainMutex_ is released; the CFData allocation therefore happens under the lock.
    CFDataRef data = nullptr;
    {
        std::lock_guard<std::mutex> lock(drainMutex_);
        EnterPropertyTransport(*devices_.rings);
        const std::size_t samples = DrainRingFrames(devices_.rings->toInternal, drainBuf_.data(),
            kPcmoMaxFrames, kRingAChannels);
        data = CFDataCreate(kCFAllocatorDefault,
            reinterpret_cast<const UInt8*>(drainBuf_.data()),
            static_cast<CFIndex>(samples * sizeof(float)));
    }
    return data != nullptr ? data : GetEmpty();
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

    // A payload that is not whole Float32 samples is rejected before the transport is entered.
    if (static_cast<std::size_t>(length) % sizeof(float) != 0) {
        return;
    }

    std::size_t written = 0;
    {
        std::lock_guard<std::mutex> lock(pushMutex_);
        EnterPropertyTransport(*devices_.rings);
        PushRingBytes(devices_.rings->toPublic,
            CFDataGetBytePtr(data), static_cast<std::size_t>(length), &written);
    }
}

} // namespace iphoneaudio
