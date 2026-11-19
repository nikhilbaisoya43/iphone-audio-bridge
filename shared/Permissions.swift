// Permission rows for the iPhone Permissions screen and the Mac panel: status, label and the row's button.
// Pure (the permissions harness tests it). The views read the real status from the official APIs and map it here.
import Foundation

/// Where one permission stands, as the official status API reports it.
enum PermissionStatus: Equatable {
    case granted
    case denied
    /// The system has not asked yet: tapping the row's button shows the system prompt.
    case notAsked
    /// No status API (Local Network), or the target app is not running (Automation): explain and link to Settings.
    case unknown
    /// Login item registered but waiting for the user's approval in System Settings.
    case needsApproval
    /// A setting the user turned off on purpose (login item): nothing to fix.
    case off
}

/// What the row's button does.
enum PermissionAction: Equatable {
    case none
    /// Shows the system prompt (only on tap, after the row explained why).
    case request
    case openSettings
}

extension PermissionStatus {
    var label: String {
        switch self {
        case .granted: return "Allowed"
        case .denied: return "Not allowed"
        case .notAsked: return "Not asked yet"
        case .unknown: return "Check in Settings"
        case .needsApproval: return "Needs approval"
        case .off: return "Off"
        }
    }

    /// Shown as a problem (orange) in the list and counted by `summary`.
    var needsAttention: Bool {
        switch self {
        case .denied, .notAsked, .needsApproval: return true
        case .granted, .unknown, .off: return false
        }
    }

    /// The button: the system prompt only while it can still be shown, otherwise Settings.
    func action(canPrompt: Bool) -> PermissionAction {
        switch self {
        case .granted, .off: return .none
        case .notAsked: return canPrompt ? .request : .openSettings
        case .denied, .unknown, .needsApproval: return .openSettings
        }
    }

    /// Result of AEDeterminePermissionToAutomateTarget (Apple Events / Automation, macOS).
    /// noErr = allowed, errAEEventNotPermitted (-1743) = denied, errAEEventWouldRequireUserConsent (-1744) = not asked,
    /// procNotFound (-600) or anything else = cannot tell now (the app is not running).
    static func automation(_ status: Int32) -> PermissionStatus {
        switch status {
        case 0: return .granted
        case -1743: return .denied
        case -1744: return .notAsked
        default: return .unknown
        }
    }

    /// Local Network has no status API. The Bonjour browser's policy-denied error means off; a Mac found or a
    /// Wi-Fi session means on; otherwise it cannot be told.
    static func localNetwork(blocked: Bool, reachedPeer: Bool) -> PermissionStatus {
        if blocked { return .denied }
        return reachedPeer ? .granted : .unknown
    }

    /// One line for a collapsed Permissions header: "All set" or "2 need attention".
    static func summary(_ all: [PermissionStatus]) -> String {
        let n = all.filter(\.needsAttention).count
        if n == 0 { return "All set" }
        return n == 1 ? "1 needs attention" : "\(n) need attention"
    }
}

extension PermissionAction {
    var title: String {
        switch self {
        case .none: return ""
        case .request: return "Allow…"
        case .openSettings: return "Open Settings"
        }
    }
}
