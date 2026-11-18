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
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.emit() }
        listener = block
        HAL.listen(dev, addr, block)
        emit()
    }

    private func detach() {
        if let dev = device, let block = listener {
            HAL.unlisten(dev, address, block)
        }
        device = nil
        listener = nil
    }

    private func emit() {
        guard let dev = device, let v = HAL.value(dev, address, initial: Float32(0)) else { return }
        onChange?(v)
    }

    /// Output-scope volume scalar: element main first, then channel 1.
    private static func volumeAddress(_ dev: AudioObjectID) -> AudioObjectPropertyAddress? {
        for element in [kAudioObjectPropertyElementMain, AudioObjectPropertyElement(1)] {
            let a = HAL.address(kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: element)
            if HAL.has(dev, a) { return a }
        }
        return nil
    }
}
