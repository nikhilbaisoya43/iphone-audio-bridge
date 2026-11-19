import AppKit
import AVFoundation
import CoreServices
import UserNotifications

/// Reads and requests the helper's permissions through the official APIs. The panel calls `AppState.refreshPermissions`
/// when it opens; nothing here polls. Requests happen only when the user taps a row's button.
enum MacPermissions {
    static let musicBundleID = "com.apple.Music"
    static let spotifyBundleID = "com.spotify.client"

    /// System Settings panes (Privacy & Security). The x-apple.systempreferences scheme is Apple's documented deep link.
    enum Pane: String {
        case accessibility = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        case automation = "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
        case microphone = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        case localNetwork = "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork"
        case notifications = "x-apple.systempreferences:com.apple.preference.notifications"
    }

    static func open(_ pane: Pane) {
        if let url = URL(string: pane.rawValue) { NSWorkspace.shared.open(url) }
    }

    /// Only the old-driver fallback opens an input; the status is shown only then.
    static func microphone() -> PermissionStatus {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .denied, .restricted: return .denied
        case .notDetermined: return .notAsked
        @unknown default: return .unknown
        }
    }

    static func requestMicrophone(_ done: @escaping () -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { _ in DispatchQueue.main.async(execute: done) }
    }

    /// Main queue callback.
    static func notifications(_ done: @escaping (PermissionStatus) -> Void) {
        UNUserNotificationCenter.current().getNotificationSettings { s in
            let status: PermissionStatus
            switch s.authorizationStatus {
            case .notDetermined: status = .notAsked
            case .denied: status = .denied
            default: status = .granted
            }
            DispatchQueue.main.async { done(status) }
        }
    }

    static func requestNotifications(_ done: @escaping () -> Void) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in
            DispatchQueue.main.async(execute: done)
        }
    }

    private static let aeQueue = DispatchQueue(label: "com.hasslefree.iphoneaudio.permissions")

    /// Apple Events permission for Music and Spotify, without prompting. Runs off the main queue (the call can block
    /// briefly); main queue callback. A player that is not running reports "cannot tell".
    static func automation(_ done: @escaping (_ music: PermissionStatus, _ spotify: PermissionStatus) -> Void) {
        aeQueue.async {
            let m = automationStatus(musicBundleID, ask: false)
            let s = automationStatus(spotifyBundleID, ask: false)
            DispatchQueue.main.async { done(m, s) }
        }
    }

    /// Shows the system's Automation prompt for one player (only on tap). The player must be running.
    static func requestAutomation(_ bundleID: String, _ done: @escaping () -> Void) {
        aeQueue.async {
            _ = automationStatus(bundleID, ask: true)
            DispatchQueue.main.async(execute: done)
        }
    }

    private static func automationStatus(_ bundleID: String, ask: Bool) -> PermissionStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
        guard let desc = target.aeDesc else { return .unknown }
        let status = AEDeterminePermissionToAutomateTarget(desc, AEEventClass(typeWildCard), AEEventID(typeWildCard), ask)
        return PermissionStatus.automation(status)
    }
}
