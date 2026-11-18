import CoreAudio
import Foundation

/// Applies the Mic / Speaker choice to the system default devices, during a session only (CoreAudio, main queue).
/// The default-device listeners are added at session start and removed at session end. Rules: DefaultDevicePlan.
final class SystemDefaults {
    private static let system = AudioObjectID(kAudioObjectSystemObject)
    private static let selectors: [AudioObjectPropertySelector] = [
        kAudioHardwarePropertyDefaultInputDevice,
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioHardwarePropertyDefaultSystemOutputDevice,
    ]

    private(set) var active = false
    /// The choice in force for this session. `.ask` until the user answers.
    private(set) var mic: MicChoice = .ask
    private(set) var speaker: SpeakerChoice = .iPhone
    /// The defaults before the public device appeared. Taken at begin, before the device is shown.
    private var previous = DefaultDevices()
    /// The start choice was applied (the public device existed). After that, listeners only revert conflicts.
    private var applied = false
    private var listeners: [AudioObjectPropertyListenerBlock] = []

    /// A question is waiting for the user's answer in this session.
    var isAsking: Bool { active && mic == .ask }

    /// Session start, before the public device is shown (conn=1). Remembers the defaults and starts listening.
    func begin(mic stored: MicChoice, speaker chosen: SpeakerChoice) {
        guard !active else { return }
        active = true
        mic = stored
        speaker = chosen
        previous = current()
        applied = false
        for selector in SystemDefaults.selectors {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.defaultsChanged() }
            listeners.append(block)
            HAL.listen(SystemDefaults.system, HAL.address(selector), block)
        }
        applyIfPossible()
    }

    /// Session end, before the public device goes away. Restores the remembered defaults that still point at the iPhone.
    func end() {
        guard active else { return }
        if DeviceIO.deviceID(uid: DeviceIO.publicUID) != nil {
            setAll(DefaultDevicePlan.restoreOnEnd(previous: previous, current: current(), publicUID: DeviceIO.publicUID,
                                                  exists: SystemDefaults.exists))
        }
        for (selector, block) in zip(SystemDefaults.selectors, listeners) {
            HAL.unlisten(SystemDefaults.system, HAL.address(selector), block)
        }
        listeners = []
        active = false
        applied = false
        mic = .ask
        previous = DefaultDevices()
    }

    /// The public device appeared or the device list changed: applies the start choice once it can.
    func devicesChanged() {
        applyIfPossible()
    }

    /// The user answered the mic question (Yes = .iPhone, No = .thisMac).
    func answerMic(_ choice: MicChoice) {
        guard isAsking, choice != .ask else { return }
        mic = choice
        if applied { apply(revertOnly: false) } else { applyIfPossible() }
    }

    /// The panel changed the stored choices. `.ask` keeps the answer already given in this session.
    func setChoices(mic stored: MicChoice, speaker newSpeaker: SpeakerChoice) {
        if stored != .ask { mic = stored }
        speaker = newSpeaker
        if applied { apply(revertOnly: false) }
    }

    // MARK: - Private (main queue)

    private func defaultsChanged() {
        applyIfPossible()
    }

    private func applyIfPossible() {
        guard active, DeviceIO.deviceID(uid: DeviceIO.publicUID) != nil else { return }
        apply(revertOnly: applied)
        applied = true
    }

    private func apply(revertOnly: Bool) {
        let changes = DefaultDevicePlan.apply(mic: mic, speaker: speaker, previous: previous, current: current(),
                                              publicUID: DeviceIO.publicUID, revertOnly: revertOnly,
                                              exists: SystemDefaults.exists)
        setAll(changes)
    }

    private func setAll(_ c: DefaultDevices) {
        if let uid = c.input { setDefault(kAudioHardwarePropertyDefaultInputDevice, uid) }
        if let uid = c.output { setDefault(kAudioHardwarePropertyDefaultOutputDevice, uid) }
        if let uid = c.systemOutput { setDefault(kAudioHardwarePropertyDefaultSystemOutputDevice, uid) }
    }

    private func setDefault(_ selector: AudioObjectPropertySelector, _ uid: String) {
        guard let dev = DeviceIO.deviceID(uid: uid) else { return }
        let st = HAL.set(SystemDefaults.system, HAL.address(selector), value: dev)
        if st != noErr { usbLog.error("set default device failed: \(st)") }
    }

    private func current() -> DefaultDevices {
        DefaultDevices(input: uid(kAudioHardwarePropertyDefaultInputDevice),
                       output: uid(kAudioHardwarePropertyDefaultOutputDevice),
                       systemOutput: uid(kAudioHardwarePropertyDefaultSystemOutputDevice))
    }

    private func uid(_ selector: AudioObjectPropertySelector) -> String? {
        guard let dev: AudioObjectID = HAL.value(SystemDefaults.system, HAL.address(selector),
                                                 initial: AudioObjectID(kAudioObjectUnknown)),
              dev != AudioObjectID(kAudioObjectUnknown) else { return nil }
        let cf: CFString? = HAL.retained(dev, HAL.address(kAudioDevicePropertyDeviceUID)).value
        return cf as String?
    }

    private static func exists(_ uid: String) -> Bool {
        DeviceIO.deviceID(uid: uid) != nil
    }
}
