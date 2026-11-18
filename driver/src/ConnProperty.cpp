#include "ConnProperty.h"

namespace iphoneaudio {

ConnectionControl::ConnectionControl(std::shared_ptr<aspl::Plugin> plugin, BridgeDevices devices)
    : plugin_(std::move(plugin))
    , devices_(std::move(devices))
{
}

void ConnectionControl::Register()
{
    devices_.internalDevice->RegisterCustomProperty(
        kConnSelector, *this, &ConnectionControl::Get, &ConnectionControl::Set);
}

CFStringRef ConnectionControl::Get() const
{
    return CreateFlagString(plugin_->HasDevice(devices_.publicDevice));
}

void ConnectionControl::Set(CFStringRef value)
{
    if (value == nullptr) {
        return;
    }

    const bool connect = CFStringCompare(value, CFSTR("1"), 0) == kCFCompareEqualTo;
    const bool disconnect = CFStringCompare(value, CFSTR("0"), 0) == kCFCompareEqualTo;
    if (!connect && !disconnect) {
        return;
    }

    if (connect) {
        if (!plugin_->HasDevice(devices_.publicDevice)) {
            plugin_->AddDevice(devices_.publicDevice);
        }
    } else {
        if (plugin_->HasDevice(devices_.publicDevice)) {
            plugin_->RemoveDevice(devices_.publicDevice);
        }
    }

    // Drop stale audio from either side of the loopback on every connection change.
    devices_.rings->toInternal.requestClear();
    devices_.rings->toPublic.requestClear();

    // Disconnect ends property transport; the IO handlers resume the rings.
    if (disconnect) {
        devices_.rings->propertyTransport.store(false, std::memory_order_release);
    }
}

} // namespace iphoneaudio
