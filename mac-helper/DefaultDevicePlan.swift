import Foundation

/// The Mac's choice for Mac apps' mic ("Ask" until the user answers) and for playback. Stored as the raw value.
enum MicChoice: String, Equatable {
    case ask, iPhone, thisMac
}

enum SpeakerChoice: String, Equatable {
    case iPhone, thisMac
}

/// Device UIDs of the three system defaults (input, output, system output). nil = none or unknown.
struct DefaultDevices: Equatable {
    var input: String?
    var output: String?
    var systemOutput: String?
}

/// Pure decisions about the system default devices. No CoreAudio here: SystemDefaults reads and writes the
/// devices and calls these. In every result a slot is nil when nothing should change for it.
/// Per-app device choices are never touched; only the three system defaults.
enum DefaultDevicePlan {
    /// The defaults to set now.
    /// - `previous`: the defaults remembered at session start, before the public device existed.
    /// - `current`: the defaults read now.
    /// - `revertOnly`: true while a session runs (listener): only undo a switch to the iPhone that conflicts with a
    ///   "This Mac" choice. False at session start and after the user answers: the choice itself is applied.
    static func apply(mic: MicChoice, speaker: SpeakerChoice, previous: DefaultDevices, current: DefaultDevices,
                      publicUID: String, revertOnly: Bool, exists: (String) -> Bool) -> DefaultDevices {
        let inputChange: String?
        switch mic {
        case .ask:
            inputChange = nil       // undecided: macOS keeps its own default until the user answers
        case .iPhone:
            inputChange = revertOnly || current.input == publicUID ? nil : publicUID
        case .thisMac:
            inputChange = current.input == publicUID ? restorable(previous.input, publicUID, exists) : nil
        }
        return DefaultDevices(
            input: inputChange,
            output: speakerChange(speaker, current: current.output, previous: previous.output,
                                  publicUID: publicUID, revertOnly: revertOnly, exists: exists),
            systemOutput: speakerChange(speaker, current: current.systemOutput, previous: previous.systemOutput,
                                        publicUID: publicUID, revertOnly: revertOnly, exists: exists))
    }

    /// Session end, before the public device goes away: a slot that still points at the iPhone goes back to the
    /// remembered device, if that device still exists. Anything the user changed meanwhile is left alone.
    static func restoreOnEnd(previous: DefaultDevices, current: DefaultDevices, publicUID: String,
                             exists: (String) -> Bool) -> DefaultDevices {
        func slot(_ prev: String?, _ cur: String?) -> String? {
            cur == publicUID ? restorable(prev, publicUID, exists) : nil
        }
        return DefaultDevices(input: slot(previous.input, current.input),
                              output: slot(previous.output, current.output),
                              systemOutput: slot(previous.systemOutput, current.systemOutput))
    }

    private static func speakerChange(_ speaker: SpeakerChoice, current: String?, previous: String?, publicUID: String,
                                      revertOnly: Bool, exists: (String) -> Bool) -> String? {
        switch speaker {
        case .iPhone:
            return revertOnly || current == publicUID ? nil : publicUID
        case .thisMac:
            return current == publicUID ? restorable(previous, publicUID, exists) : nil
        }
    }

    /// A remembered device that is not the iPhone itself and still exists.
    private static func restorable(_ uid: String?, _ publicUID: String, _ exists: (String) -> Bool) -> String? {
        guard let uid, uid != publicUID, exists(uid) else { return nil }
        return uid
    }
}
