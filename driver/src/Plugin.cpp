// Entry point for the iPhoneAudio HAL plug-in (CFPlugIn factory).
#include "AudioProperty.h"
#include "BridgeDevices.h"
#include "ConnProperty.h"
#include "ModeProperty.h"

#include <aspl/Context.hpp>
#include <aspl/Driver.hpp>
#include <aspl/Plugin.hpp>
#include <aspl/Tracer.hpp>

#include <CoreAudio/AudioServerPlugIn.h>

namespace iphoneaudio {

struct Bridge
{
    std::shared_ptr<aspl::Driver> driver;
    std::shared_ptr<ConnectionControl> conn; // must outlive the devices' property hooks
    std::shared_ptr<ModeControl> mode;       // 'mius' / 'ltcy'; same lifetime rule
    std::shared_ptr<AudioControl> audio;     // 'pcmo' / 'pcmi'; same lifetime rule
};

Bridge CreateBridge()
{
    // Tracer is a no-op in release; nothing is logged from IO paths in any case.
    auto tracer = std::make_shared<aspl::Tracer>(aspl::Tracer::Mode::Noop);
    auto context = std::make_shared<aspl::Context>(tracer);

    aspl::PluginParameters pluginParams;
    pluginParams.Manufacturer = kPublicDeviceManufacturer;
    auto plugin = std::make_shared<aspl::Plugin>(context, pluginParams);

    BridgeDevices devices = CreateBridgeDevices(context);

    // Internal device is always present; the public device is added only on "conn" = 1.
    plugin->AddDevice(devices.internalDevice);

    auto conn = std::make_shared<ConnectionControl>(plugin, devices);
    conn->Register();

    auto mode = std::make_shared<ModeControl>(devices);
    mode->Register();

    auto audio = std::make_shared<AudioControl>(devices);
    audio->Register();

    Bridge bridge;
    bridge.driver = std::make_shared<aspl::Driver>(context, plugin);
    bridge.conn = std::move(conn);
    bridge.mode = std::move(mode);
    bridge.audio = std::move(audio);
    return bridge;
}

} // namespace iphoneaudio

extern "C" __attribute__((visibility("default"))) void* iPhoneAudio_Create(
    CFAllocatorRef /*allocator*/, CFUUIDRef typeUUID)
{
    if (typeUUID == nullptr || !CFEqual(typeUUID, kAudioServerPlugInTypeUUID)) {
        return nullptr;
    }

    // Keep the whole object graph alive for the life of the process.
    static iphoneaudio::Bridge bridge = iphoneaudio::CreateBridge();
    return bridge.driver->GetReference();
}
