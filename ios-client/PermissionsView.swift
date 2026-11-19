// Permissions screen: what each permission is for, its current status, and one button.
// Nothing is requested on open: a prompt appears only when the user taps Allow after reading why.
// Status is re-read when the screen appears and when the app becomes active again (back from Settings). No polling.
import ActivityKit
import AVFoundation
import SwiftUI
import UIKit
import UserNotifications

struct PermissionsView: View {
    @ObservedObject var browser: Browser
    @ObservedObject var session: Session

    @State private var mic: PermissionStatus = .unknown
    @State private var notifications: PermissionStatus = .unknown
    @State private var liveActivities: PermissionStatus = .unknown

    var body: some View {
        List {
            Section {
                row(icon: "mic.fill", title: "Microphone",
                    detail: "Lets Mac apps use your iPhone as their mic. It turns on only while a Mac app is using it, then turns off.",
                    status: mic, canPrompt: true, request: requestMic, settings: UIApplication.openSettingsURLString)
                row(icon: "wifi", title: "Local Network",
                    detail: "Finds your Mac on the same Wi-Fi and streams audio. Audio stays on your network and is encrypted.",
                    status: localNetwork, canPrompt: false, request: {}, settings: UIApplication.openSettingsURLString)
                row(icon: "bell.badge.fill", title: "Notifications",
                    detail: "One alert when your Mac wants the iPhone mic while the iPhone is locked, so you can unlock it.",
                    status: notifications, canPrompt: true, request: requestNotifications,
                    settings: UIApplication.openNotificationSettingsURLString)
                if #available(iOS 16.2, *) {
                    row(icon: "rectangle.badge.play", title: "Live Activities",
                        detail: "Shows the Mac's song and controls on the Lock Screen while something plays.",
                        status: liveActivities, canPrompt: false, request: {},
                        settings: UIApplication.openSettingsURLString)
                }
            } footer: {
                Text("Nothing is asked until you tap Allow. You can change any of these later in Settings > Audio Bridge.")
            }
        }
        .navigationTitle("Permissions")
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    /// Local Network has no status API: the browser's policy-denied error, a Mac found, or a Wi-Fi session tell.
    private var localNetwork: PermissionStatus {
        PermissionStatus.localNetwork(blocked: browser.failure == Browser.localNetworkMessage,
                                      reachedPeer: !browser.macs.isEmpty || session.kind == "Wi-Fi")
    }

    private func row(icon: String, title: String, detail: String, status: PermissionStatus, canPrompt: Bool,
                     request: @escaping () -> Void, settings: String) -> some View {
        let action = status.action(canPrompt: canPrompt)
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundColor(.accentColor)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title).font(.headline)
                    Spacer()
                    Text(status.label)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(status == .granted ? .green : status.needsAttention ? .orange : .secondary)
                }
                Text(detail).font(.footnote).foregroundColor(.secondary)
                if action != .none {
                    Button(action.title) {
                        if action == .request {
                            request()
                        } else if let url = URL(string: settings) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .padding(.top, 2)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func refresh() {
        mic = Self.micStatus()
        UNUserNotificationCenter.current().getNotificationSettings { s in
            let status: PermissionStatus
            switch s.authorizationStatus {
            case .notDetermined: status = .notAsked
            case .denied: status = .denied
            default: status = .granted          // authorized, provisional, ephemeral
            }
            DispatchQueue.main.async { notifications = status }
        }
        if #available(iOS 16.2, *) {
            liveActivities = ActivityAuthorizationInfo().areActivitiesEnabled ? .granted : .denied
        }
    }

    private static func micStatus() -> PermissionStatus {
        if #available(iOS 17, *) {
            switch AVAudioApplication.shared.recordPermission {
            case .granted: return .granted
            case .denied: return .denied
            default: return .notAsked
            }
        }
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted: return .granted
        case .denied: return .denied
        default: return .notAsked
        }
    }

    /// The system prompt only. The mic itself stays off until a Mac app uses it.
    private func requestMic() {
        let done: (Bool) -> Void = { _ in DispatchQueue.main.async { mic = Self.micStatus() } }
        if #available(iOS 17, *) {
            AVAudioApplication.requestRecordPermission(completionHandler: done)
        } else {
            AVAudioSession.sharedInstance().requestRecordPermission(done)
        }
    }

    private func requestNotifications() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in
            DispatchQueue.main.async(execute: refresh)
        }
    }
}
