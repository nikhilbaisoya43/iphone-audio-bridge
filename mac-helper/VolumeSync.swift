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

    /// Sets the public device's output volume (0...1) and reports it at once. Main queue.
    /// Uses the main element when it is writable, otherwise the left and right channels. Other devices are untouched.
    func set(_ level: Float) {
        guard let dev = device else { return }
        let v = Float32(min(max(level, 0), 1))
        let main = HAL.address(kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput,
                               element: kAudioObjectPropertyElementMain)
        if HAL.isSettable(dev, main) {
            HAL.set(dev, main, value: v)
        } else {
            for element in [AudioObjectPropertyElement(1), AudioObjectPropertyElement(2)] {
                let a = HAL.address(kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: element)
                if HAL.isSettable(dev, a) { HAL.set(dev, a, value: v) }
            }
        }
        emit()
    }

    /// True when our volume writes would take effect (main element, or channel 1 / 2 when that is what exists).
    var isSettable: Bool {
        guard let dev = device else { return false }
        let main = HAL.address(kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput,
                               element: kAudioObjectPropertyElementMain)
        if HAL.isSettable(dev, main) { return true }
        return [AudioObjectPropertyElement(1), AudioObjectPropertyElement(2)].contains {
            HAL.isSettable(dev, HAL.address(kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: $0))
        }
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
