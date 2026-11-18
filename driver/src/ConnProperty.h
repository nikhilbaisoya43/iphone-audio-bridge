// Custom property 'conn' on the internal device. CFString "1" adds the public device to the
// plugin (visible in Sound menus), "0" removes it.
#pragma once

#include "BridgeDevices.h"

#include <aspl/Device.hpp>
#include <aspl/Plugin.hpp>

#include <memory>

namespace iphoneaudio {

// 'conn' = 0x636F6E6E
constexpr AudioObjectPropertySelector kConnSelector = 0x636F6E6E;

class ConnectionControl
{
public:
    ConnectionControl(std::shared_ptr<aspl::Plugin> plugin, BridgeDevices devices);

    // Registers the 'conn' custom property on the internal device. The caller must keep
    // this object alive for as long as the device exists.
    void Register();

    // Getter: returns a freshly created CFString ("1" or "0"); caller owns it.
    CFStringRef Get() const;

    // Setter: CFString "1" or "0"; other values are ignored.
    void Set(CFStringRef value);

private:
    std::shared_ptr<aspl::Plugin> plugin_;
    BridgeDevices devices_;
};

} // namespace iphoneaudio
