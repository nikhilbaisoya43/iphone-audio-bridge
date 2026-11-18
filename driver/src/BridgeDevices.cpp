#include "BridgeDevices.h"
#include "ModeProperty.h"

#include <mach/mach_time.h>

#include <cstring>
#include <thread>

namespace iphoneaudio {

namespace {

// Interleaved native-endian Float32 PCM at kSampleRate.
AudioStreamBasicDescription FloatFormat(UInt32 channels)
{
    AudioStreamBasicDescription f{};
    f.mSampleRate = kSampleRate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked |
                     kAudioFormatFlagsNativeEndian;
    f.mBitsPerChannel = 32;
    f.mChannelsPerFrame = channels;
    f.mBytesPerFrame = 4 * channels;
    f.mFramesPerPacket = 1;
    f.mBytesPerPacket = 4 * channels;
    return f;
}

aspl::StreamParameters StreamOf(aspl::Direction dir, UInt32 channels)
{
    aspl::StreamParameters p;
    p.Direction = dir;
    p.StartingChannel = 1;
    p.Format = FloatFormat(channels);
    p.Latency = 0;
    return p;
}

} // namespace

// ---------------------------------------------------------------------------
// RingIOHandler
// ---------------------------------------------------------------------------

RingIOHandler::RingIOHandler(std::shared_ptr<BridgeRings> rings,
    bool isPublic,
    std::shared_ptr<aspl::MuteControl> mute)
    : rings_(std::move(rings))
    , isPublic_(isPublic)
    , mute_(std::move(mute))
{
}

// RT path. No allocation, no locks, no logging.
void RingIOHandler::OnReadClientInput(const std::shared_ptr<aspl::Client>& /*client*/,
    const std::shared_ptr<aspl::Stream>& /*stream*/,
    Float64 /*zeroTimestamp*/,
    Float64 timestamp,
    void* bytes,
    UInt32 bytesCount)
{
    auto* out = static_cast<float*>(bytes);
    const std::size_t samples = bytesCount / sizeof(float);

    // Activity marker for the 'mius' property (Auto mode). A single relaxed atomic store.
    if (isPublic_) {
        rings_->lastPublicInputTicks.store(mach_absolute_time(), std::memory_order_relaxed);
    }

    // Another client reading in the same IO cycle gets the same samples.
    if (cacheValid_ && cacheTimestamp_ == timestamp && cacheBytes_ == bytesCount) {
        std::memcpy(out, cache_.data(), bytesCount);
        return;
    }

    // Property transport: ring A is drained by 'pcmo', so the internal input is silence here.
    if (!isPublic_ && rings_->propertyTransport.load()) {
        std::memset(out, 0, bytesCount);
        cacheValid_ = false;
        return;
    }

    if (isPublic_) {
        // Latency guard: 'pcmi' pushes at the helper's pace, so ring B can build up. Drop the
        // oldest audio before it turns into delay (no-op below 200 ms).
        rings_->toPublic.trimToNewest(kRingBTrimTriggerSamples, kRingBTrimKeepSamples, 1);
        rings_->toPublic.read(out, samples); // ring B (mono)
    } else {
        rings_->toInternal.read(out, samples); // ring A (stereo)
    }

    if (bytesCount <= kCacheSamples * sizeof(float)) {
        std::memcpy(cache_.data(), out, bytesCount);
        cacheValid_ = true;
        cacheTimestamp_ = timestamp;
        cacheBytes_ = bytesCount;
    } else {
        cacheValid_ = false;
    }
}

// Volume is NOT applied here (the phone applies gain). Only mute is honoured, so that
// Mac mute silences the stream; the default Stream::ApplyProcessing (which would also
// apply the volume scalar) is intentionally bypassed.
void RingIOHandler::OnProcessMixedOutput(const std::shared_ptr<aspl::Stream>& /*stream*/,
    Float64 /*zeroTimestamp*/,
    Float64 /*timestamp*/,
    Float32* frames,
    UInt32 frameCount,
    UInt32 channelCount)
{
    if (mute_) {
        mute_->ApplyProcessing(frames, frameCount, channelCount);
    }
}

void RingIOHandler::OnWriteMixedOutput(const std::shared_ptr<aspl::Stream>& /*stream*/,
    Float64 /*zeroTimestamp*/,
    Float64 /*timestamp*/,
    const void* bytes,
    UInt32 bytesCount)
{
    const auto* in = static_cast<const float*>(bytes);
    const std::size_t samples = bytesCount / sizeof(float);

    if (isPublic_) {
        rings_->toInternal.write(in, samples); // ring A (stereo)
    } else {
        // Property transport: ring B is produced by 'pcmi', so internal output is ignored.
        if (rings_->propertyTransport.load()) {
            return;
        }
        rings_->toPublic.write(in, samples); // ring B (mono)
    }
}

// ---------------------------------------------------------------------------
// Internal device gate
// ---------------------------------------------------------------------------

namespace {

// Upper bound for the control-side wait for an in-flight internal DoIO (about tens of ms).
constexpr std::size_t kTransportWaitIterations = 10000;

} // namespace

GatedInternalDevice::GatedInternalDevice(std::shared_ptr<const aspl::Context> context,
    const aspl::DeviceParameters& params,
    std::shared_ptr<BridgeRings> rings)
    : aspl::Device(std::move(context), params)
    , rings_(std::move(rings))
{
}

// RT path. Refuse the operation outright while the property transport owns the rings.
OSStatus GatedInternalDevice::WillDoIOOperationImpl(UInt32 clientID,
    UInt32 operationID,
    Boolean* outWillDo,
    Boolean* outWillDoInPlace)
{
    if (rings_->propertyTransport.load()) {
        *outWillDo = false;
        *outWillDoInPlace = false;
        return kAudioHardwareNoError;
    }
    return aspl::Device::WillDoIOOperationImpl(clientID, operationID, outWillDo, outWillDoInPlace);
}

// RT path. Counts DoIO calls so that EnterPropertyTransport() can wait for them.
OSStatus GatedInternalDevice::DoIOOperation(AudioObjectID objectID,
    AudioObjectID streamID,
    UInt32 clientID,
    UInt32 operationID,
    UInt32 ioBufferFrameSize,
    const AudioServerPlugInIOCycleInfo* ioCycleInfo,
    void* ioMainBuffer,
    void* ioSecondaryBuffer)
{
    rings_->internalIOInFlight.fetch_add(1);
    const OSStatus status = aspl::Device::DoIOOperation(objectID, streamID, clientID, operationID,
        ioBufferFrameSize, ioCycleInfo, ioMainBuffer, ioSecondaryBuffer);
    rings_->internalIOInFlight.fetch_sub(1);
    return status;
}

// Control thread. The seq_cst store and the seq_cst counter form a Dekker pair with the
// checks above: a DoIO that increments the counter after our load of zero must observe
// propertyTransport == true, so it cannot touch the rings. A DoIO already in flight is
// waited for below, which is what keeps the property side and the internal device from
// ever holding the same ring at once.
void EnterPropertyTransport(BridgeRings& rings)
{
    rings.propertyTransport.store(true);
    for (std::size_t i = 0; i < kTransportWaitIterations && rings.internalIOInFlight.load() != 0; ++i) {
        std::this_thread::yield();
    }
}

// ---------------------------------------------------------------------------
// Device construction (control thread, not RT)
// ---------------------------------------------------------------------------

BridgeDevices CreateBridgeDevices(std::shared_ptr<const aspl::Context> context)
{
    auto rings = std::make_shared<BridgeRings>();

    // Public device: 2ch output, 1ch input, Float32 48 kHz.
    aspl::DeviceParameters pubParams;
    pubParams.Name = kPublicDeviceName;
    pubParams.Manufacturer = kPublicDeviceManufacturer;
    pubParams.DeviceUID = kPublicDeviceUID;
    pubParams.ModelUID = "com.hasslefree.iphoneaudio.model";
    pubParams.SampleRate = kSampleRate;
    pubParams.ChannelCount = 2;
    pubParams.EnableMixing = true;

    auto pub = std::make_shared<aspl::Device>(context, pubParams);

    // Output latency lives on the output stream: HAL adds stream latency to device latency,
    // so this changes output latency only and leaves the input side untouched.
    aspl::StreamParameters outParams = StreamOf(aspl::Direction::Output, 2);
    outParams.Latency = kDefaultOutputLatencyFrames;
    auto outStream = pub->AddStreamAsync(outParams);
    pub->AddStreamAsync(StreamOf(aspl::Direction::Input, 1));

    // Volume + mute controls so Mac volume keys / mute reach the device. They are NOT
    // attached to the stream, so libASPL's Stream::ApplyProcessing() never attenuates;
    // the volume value is read by the helper, which forwards it to the phone.
    pub->AddVolumeControlAsync(kAudioObjectPropertyScopeOutput);
    auto mute = pub->AddMuteControlAsync(kAudioObjectPropertyScopeOutput);

    pub->SetIOHandler(std::make_shared<RingIOHandler>(rings, true, mute));

    // Internal device: 2ch input, 1ch output, always present but hidden from clients.
    aspl::DeviceParameters intParams;
    intParams.Name = kInternalDeviceName;
    intParams.Manufacturer = kPublicDeviceManufacturer;
    intParams.DeviceUID = kInternalDeviceUID;
    intParams.ModelUID = "com.hasslefree.iphoneaudio.internal.model";
    intParams.SampleRate = kSampleRate;
    intParams.ChannelCount = 2;
    intParams.EnableMixing = true;

    auto internal = std::make_shared<GatedInternalDevice>(context, intParams, rings);
    internal->AddStreamAsync(StreamOf(aspl::Direction::Input, 2));
    internal->AddStreamAsync(StreamOf(aspl::Direction::Output, 1));
    (void)internal->SetIsHidden(true);
    internal->SetIOHandler(std::make_shared<RingIOHandler>(rings, false, nullptr));

    BridgeDevices out;
    out.publicDevice = std::move(pub);
    out.internalDevice = std::move(internal);
    out.publicOutput = std::move(outStream);
    out.rings = std::move(rings);
    return out;
}

} // namespace iphoneaudio
