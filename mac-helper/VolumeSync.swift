import CoreAudio
import Foundation

/// Watches the public device's output volume and reports it (main queue).
/// The device only exists while the driver's 'conn' is "1", so `refresh()` is called on device-list changes.
final class VolumeSync {
    /// Called on the main queue with the current scalar 0...1 (also once right after attaching).
    var onChange: ((Float) -> Void)?

    private var device: AudioObjectID?
    private var address = AudioObjectPropertyAddress()
    private var listener: AudioObjectPropertyListenerBlock?

    /// Re-attaches to the public device if it appeared/disappeared.
    func refresh() {
        let found = DeviceIO.deviceID(uid: DeviceIO.publicUID)
        if found == device { return }
        detach()
        guard let dev = found, let addr = VolumeSync.volumeAddress(dev) else { return }
        device = dev
        address = addr
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.emit()
        }
        listener = block
        _ = AudioObjectAddPropertyListenerBlock(dev, &address, DispatchQueue.main, block)
        emit()
    }

    private func detach() {
        if let dev = device, let block = listener {
            var a = address
            _ = AudioObjectRemovePropertyListenerBlock(dev, &a, DispatchQueue.main, block)
        }
        device = nil
        listener = nil
    }

    private func emit() {
        guard let dev = device, let v = readVolume(dev) else { return }
        onChange?(v)
    }

    private func readVolume(_ dev: AudioObjectID) -> Float? {
        var a = address
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    /// Output-scope volume scalar: element main first, then channel 1.
    private static func volumeAddress(_ dev: AudioObjectID) -> AudioObjectPropertyAddress? {
        for element in [kAudioObjectPropertyElementMain, AudioObjectPropertyElement(1)] {
            let a = DeviceIO.addr(kAudioDevicePropertyVolumeScalar,
                                  scope: kAudioDevicePropertyScopeOutput, element: element)
            var probe = a
            if AudioObjectHasProperty(dev, &probe) { return a }
        }
        return nil
    }
}
