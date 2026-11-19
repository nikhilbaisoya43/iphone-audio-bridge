import AppKit
import ServiceManagement
import SwiftUI

/// Menu bar panel (`.window` style). The layout is fixed: live values change the text inside
/// rows, but rows do not appear or vanish under the pointer. The one exception is the pairing
/// card at the top, which only exists while a pairing prompt is pending.
struct MenuBarView: View {
    @ObservedObject var state: AppState

    /// Inline rename / forget confirmation. At most one row is in an inline state at a time.
    @State private var renamingID: Data?
    @State private var renameDraft = ""
    @State private var forgetID: Data?
    @State private var rememberMic = false
    @State private var permissionsShown = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let prompt = state.pairingPrompt {
                pairingCard(prompt)
                Divider()
            }

            if state.micQuestion {
                micQuestionCard
                Divider()
            }

            statusCard

            modeSection

            Divider()

            audioSection

            Divider()

            pairedSection

            Divider()

            controlsSection

            Divider()

            permissionsSection

            Divider()

            footer
        }
        .padding(14)
        .frame(width: 300)
        .onAppear {
            state.refreshLoginItem()
            state.refreshPermissions()
        }
        // The panel is a window: it becomes key each time it opens, so the login-item and permission state is re-read then.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            state.refreshLoginItem()
            state.refreshPermissions()
        }
    }

    // MARK: - Pairing

    private func pairingCard(_ prompt: PairingPrompt) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Pair \"\(prompt.peerName)\"?")
                .font(.headline)
                .lineLimit(2)
            Text("Code")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(spacedCode(prompt.code))
                .font(.system(size: 28, weight: .semibold, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .center)
            HStack {
                Button("Deny") { state.decidePairing(false) }
                Spacer()
                Button("Allow") { state.decidePairing(true) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }

    /// "123456" -> "123 456" (any other length is shown as-is).
    private func spacedCode(_ code: String) -> String {
        guard code.count == 6 else { return code }
        return "\(code.prefix(3)) \(code.suffix(3))"
    }

    // MARK: - Status

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                // The app icon's symbol; its colour carries the state (the menu bar icon keeps the state symbols).
                Image(systemName: "iphone.radiowaves.left.and.right")
                    .font(.system(size: 22))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(statusColor)
                    .frame(width: 28)
                    .help(statusTitle)
                VStack(alignment: .leading, spacing: 2) {
                    Text(statusTitle)
                        .font(.headline)
                        .lineLimit(1)
                    // Blank placeholder keeps the card height constant when there is no subtitle.
                    Text(statusSubtitle.isEmpty ? " " : statusSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 6) {
                pill("Sending audio", on: state.sendingAudio)
                pill("Mic in use", on: state.micNeeded)
                Spacer(minLength: 0)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }

    /// Red: driver missing. Grey: no session. Orange: a Mac app uses the iPhone mic. Green: connected.
    private var statusColor: Color {
        if !state.driverInstalled { return .red }
        if state.userDisconnected || state.connection == nil { return .secondary }
        if state.micNeeded { return .orange }
        return .green
    }

    private var statusTitle: String {
        if !state.driverInstalled { return "Driver not installed" }
        if state.userDisconnected { return "Disconnected" }
        if let c = state.connection { return "Connected to \(c.name)" }
        return "Waiting for iPhone…"
    }

    /// "Wi-Fi · 10 ms" or "USB · 5 ms". RTT is rounded to 5 ms steps so the text does not jitter every second.
    private var statusSubtitle: String {
        guard state.driverInstalled, !state.userDisconnected, let c = state.connection else { return "" }
        guard let rtt = c.rttMs else { return c.kind }
        let rounded = max(5, Int((Double(rtt) / 5).rounded()) * 5)
        return "\(c.kind) · \(rounded) ms"
    }

    private func pill(_ text: String, on: Bool) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(on ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.1)))
            .foregroundStyle(on ? Color.primary : Color.secondary)
    }

    // MARK: - Mode

    private var modeSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Mode", selection: Binding(
                get: { state.latencyChoice },
                set: { state.setLatencyChoice($0) }
            )) {
                ForEach(LatencyChoice.allCases, id: \.self) { choice in
                    Text(choice.segmentTitle).tag(choice)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(modeCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var modeCaption: String {
        guard let p = state.profile else { return "Applies when an iPhone connects" }
        return "\(p.label) · ≈\(p.bufferMs) ms"
    }

    // MARK: - Mic and speaker choice

    /// Shown while a session waits for Yes / No (the same question is a notification).
    private var micQuestionCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Use iPhone mic for Mac apps?")
                .font(.headline)
                .lineLimit(2)
            HStack {
                Toggle("Remember", isOn: $rememberMic)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                Spacer(minLength: 0)
            }
            HStack {
                Button("No") { state.answerMicQuestion(useiPhone: false, remember: rememberMic) }
                Spacer()
                Button("Yes") { state.answerMicQuestion(useiPhone: true, remember: rememberMic) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }

    /// Which device the Mac uses for Mac apps' mic and for playback while the iPhone is connected.
    private var audioSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Mic for Mac apps")
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker("Mic for Mac apps", selection: Binding(
                get: { state.micChoice },
                set: { state.setMicChoice($0) }
            )) {
                Text("Ask").tag(MicChoice.ask)
                Text("iPhone").tag(MicChoice.iPhone)
                Text("This Mac").tag(MicChoice.thisMac)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text("Speaker")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 2)
            Picker("Speaker", selection: Binding(
                get: { state.speakerChoice },
                set: { state.setSpeakerChoice($0) }
            )) {
                Text("iPhone").tag(SpeakerChoice.iPhone)
                Text("This Mac").tag(SpeakerChoice.thisMac)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    // MARK: - Paired iPhones

    private var pairedSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Paired iPhones")
                .font(.subheadline.weight(.semibold))
            if state.pairedPeers.isEmpty {
                Text("No paired iPhones")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(state.pairedPeers, id: \.id) { peer in
                peerRow(peer)
            }
        }
    }

    @ViewBuilder
    private func peerRow(_ peer: PairedPeer) -> some View {
        if renamingID == peer.id {
            HStack(spacing: 6) {
                TextField("Name", text: $renameDraft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { commitRename(peer) }
                Button("Save") { commitRename(peer) }
                Button("Cancel") { renamingID = nil }
            }
            .controlSize(.small)
        } else if forgetID == peer.id {
            HStack(spacing: 6) {
                Text("Forget \(peer.name)?")
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button("Cancel") { forgetID = nil }
                Button("Forget", role: .destructive) {
                    forgetID = nil
                    state.forget(peer)
                }
            }
            .controlSize(.small)
        } else {
            HStack(spacing: 6) {
                Image(systemName: "iphone")
                    .foregroundStyle(.secondary)
                Text(peer.name)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button("Rename") {
                    renameDraft = peer.name
                    renamingID = peer.id
                    forgetID = nil
                }
                .buttonStyle(.borderless)
                Button("Forget") {
                    forgetID = peer.id
                    renamingID = nil
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.red)
            }
            .controlSize(.small)
        }
    }

    private func commitRename(_ peer: PairedPeer) {
        state.renamePeer(peer, to: renameDraft)
        renamingID = nil
    }

    // MARK: - Controls

    private var controlsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if state.userDisconnected {
                    Button("Reconnect") { state.reconnect() }
                } else {
                    Button("Disconnect") { state.disconnect() }
                        .disabled(state.connection == nil)
                }
                Spacer(minLength: 0)
            }
            Toggle("Launch at login", isOn: Binding(
                get: { state.launchAtLogin },
                set: { state.setLaunchAtLogin($0) }
            ))
            .toggleStyle(.switch)
        }
    }

    // MARK: - Permissions

    /// Collapsed by default; the header line keeps its height while statuses change. Expanding is the user's click.
    private var permissionsSection: some View {
        DisclosureGroup(isExpanded: $permissionsShown) {
            VStack(alignment: .leading, spacing: 10) {
                permissionRow(icon: "accessibility", title: "Accessibility",
                              detail: "Only to send play, pause and next media keys to browsers and other apps, and read their window title. Music and Spotify work without it.",
                              status: accessibilityStatus, label: state.mediaKeysTrusted ? nil : "Off",
                              canPrompt: true, request: state.requestMediaKeysAccess,
                              settings: { MacPermissions.open(.accessibility) })
                permissionRow(icon: "music.note", title: "Music control",
                              detail: "Reads the song in Music and sends play, pause, next so your iPhone can control it.",
                              status: state.musicAutomation, label: automationLabel(state.musicAutomation, app: "Music"),
                              canPrompt: true, request: { state.requestAutomation(MacPermissions.musicBundleID) },
                              settings: { MacPermissions.open(.automation) })
                permissionRow(icon: "music.note.list", title: "Spotify control",
                              detail: "The same for Spotify.",
                              status: state.spotifyAutomation, label: automationLabel(state.spotifyAutomation, app: "Spotify"),
                              canPrompt: true, request: { state.requestAutomation(MacPermissions.spotifyBundleID) },
                              settings: { MacPermissions.open(.automation) })
                permissionRow(icon: "bell.badge", title: "Notifications",
                              detail: "Asks \"Use iPhone mic?\" when an iPhone connects and this panel is closed.",
                              status: state.notificationStatus, label: nil,
                              canPrompt: true, request: state.requestNotifications,
                              settings: { MacPermissions.open(.notifications) })
                if state.usingFallback {
                    permissionRow(icon: "mic", title: "Microphone",
                                  detail: "Only the old driver needs this, to pass the iPhone mic to Mac apps.",
                                  status: state.micStatus, label: nil,
                                  canPrompt: true, request: state.requestMicrophone,
                                  settings: { MacPermissions.open(.microphone) })
                }
                if #available(macOS 15, *) {
                    permissionRow(icon: "wifi", title: "Local Network",
                                  detail: "Lets your iPhone find this Mac on Wi-Fi. Audio stays on your network, encrypted.",
                                  status: localNetworkStatus, label: nil, canPrompt: false, request: {},
                                  settings: { MacPermissions.open(.localNetwork) })
                }
                permissionRow(icon: "power", title: "Open at login",
                              detail: "Starts the bridge when you log in, so the iPhone can connect any time.",
                              status: loginStatus, label: state.launchAtLogin ? "On" : nil,
                              canPrompt: false, request: {},
                              settings: { SMAppService.openSystemSettingsLoginItems() })
            }
            .padding(.top, 6)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill")
                    .foregroundStyle(.secondary)
                Text("Permissions")
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                Text(PermissionStatus.summary(permissionStatuses))
                    .font(.caption)
                    .foregroundStyle(permissionStatuses.contains(where: \.needsAttention) ? Color.orange : Color.secondary)
            }
            .contentShape(Rectangle())
            .onTapGesture { withAnimation { permissionsShown.toggle() } }
        }
    }

    private var accessibilityStatus: PermissionStatus { state.mediaKeysTrusted ? .granted : .notAsked }

    private var loginStatus: PermissionStatus {
        if state.launchAtLogin { return .granted }
        return state.loginNeedsApproval ? .needsApproval : .off
    }

    private var localNetworkStatus: PermissionStatus {
        PermissionStatus.localNetwork(blocked: false, reachedPeer: state.connection?.kind == "Wi-Fi")
    }

    private var permissionStatuses: [PermissionStatus] {
        var all = [accessibilityStatus, state.musicAutomation, state.spotifyAutomation, state.notificationStatus, loginStatus]
        if state.usingFallback { all.append(state.micStatus) }
        return all
    }

    /// Automation can be checked only while the player runs.
    private func automationLabel(_ status: PermissionStatus, app: String) -> String? {
        status == .unknown ? "Open \(app) to check" : nil
    }

    private func permissionRow(icon: String, title: String, detail: String, status: PermissionStatus, label: String?,
                               canPrompt: Bool, request: @escaping () -> Void,
                               settings: @escaping () -> Void) -> some View {
        let action = status.action(canPrompt: canPrompt)
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(Color.accentColor)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(title).font(.callout)
                    Spacer(minLength: 0)
                    Text(label ?? status.label)
                        .font(.caption)
                        .foregroundStyle(status == .granted ? Color.green
                                         : status.needsAttention ? Color.orange : Color.secondary)
                }
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if action != .none {
                    Button(action.title) { action == .request ? request() : settings() }
                        .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Footer

    /// "Paired with …" is shown by the status card and the list now, so it is not repeated here.
    private var visibleNotice: String? {
        guard let note = state.notice, !note.hasPrefix("Paired with ") else { return nil }
        return note
    }

    private var footer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                if state.usingFallback {
                    Text("Old driver — reinstall to remove the mic dot")
                }
                if let note = visibleNotice {
                    Text(note)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Quit") {
                state.disconnect()          // bye is written before the transport closes
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
            .controlSize(.small)
        }
    }
}

private extension LatencyChoice {
    /// Short segment label; the full `title` stays in the model.
    var segmentTitle: String {
        switch self {
        case .auto: return "Auto"
        case .calls: return "Calls"
        case .music: return "Music"
        }
    }
}
