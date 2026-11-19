import Foundation

/// Latency profile: phone jitter target, Mac->phone Opus bitrate and the driver's reported output latency.
enum LatencyProfile: UInt8 {
    case call = 0     // low delay for calls
    case music = 1    // smooth playback, keeps video in lip-sync

    var label: String { self == .call ? "Call" : "Music" }
    var bufferMs: Int { self == .call ? 60 : 200 }
    var bitRate: Int { self == .call ? 128_000 : 256_000 }
    var driverLatencyFrames: UInt32 { self == .call ? 4_800 : 14_400 }   // 100 ms / 300 ms at 48 kHz (lip-sync)
}

/// Menu choice. Auto follows whether any app reads the public input device.
enum LatencyChoice: String, CaseIterable {
    case auto, calls, music

    var title: String {
        switch self {
        case .auto: return "Auto"
        case .calls: return "Calls (low delay)"
        case .music: return "Music & video (smooth)"
        }
    }
}

/// Which parts of the mode changed in one evaluation.
struct ModeChange: Equatable {
    var profile: Bool
    var mic: Bool
    var any: Bool { profile || mic }
}

/// Chooses the effective profile and whether the iPhone mic is needed.
/// Profile: Auto: CALL as soon as input is read; back to MUSIC only after
/// the input has been idle for `idleHoldSeconds`. Fixed choices apply immediately.
/// micNeeded ignores the latency choice: on as soon as the public input is read, off after
/// `idleHoldSeconds` without a read.
/// Main queue only.
final class ModePolicy {
    static let idleHoldSeconds: TimeInterval = 3
    private static let defaultsKey = "latencyChoice"

    var choice: LatencyChoice {
        didSet { UserDefaults.standard.set(choice.rawValue, forKey: ModePolicy.defaultsKey) }
    }
    private(set) var effective: LatencyProfile = .music
    private(set) var micNeeded = false
    private var lastActive: TimeInterval?
    private var lastMicActive: TimeInterval?

    init() {
        let saved = UserDefaults.standard.string(forKey: ModePolicy.defaultsKey)
        choice = saved.flatMap(LatencyChoice.init(rawValue:)) ?? .auto
    }

    /// Resets state at session start and returns the profile to start with. The mic starts off.
    func begin() -> LatencyProfile {
        lastActive = nil
        lastMicActive = nil
        micNeeded = false
        effective = fixedProfile ?? .music
        return effective
    }

    /// Feeds one poll sample. Reports which of profile / micNeeded changed.
    func evaluate(inputActive: Bool, now: TimeInterval) -> ModeChange {
        let beforeProfile = effective
        let beforeMic = micNeeded

        if inputActive {
            lastMicActive = now
            micNeeded = true
        } else if micNeeded, let last = lastMicActive, now - last >= ModePolicy.idleHoldSeconds {
            micNeeded = false
        }

        if let fixed = fixedProfile {
            effective = fixed
        } else if inputActive {
            lastActive = now
            effective = .call
        } else if effective == .call, let last = lastActive, now - last >= ModePolicy.idleHoldSeconds {
            effective = .music
        }
        return ModeChange(profile: effective != beforeProfile, mic: micNeeded != beforeMic)
    }

    private var fixedProfile: LatencyProfile? {
        switch choice {
        case .auto: return nil
        case .calls: return .call
        case .music: return .music
        }
    }
}
