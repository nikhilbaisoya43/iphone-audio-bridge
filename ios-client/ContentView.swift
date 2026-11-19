// Minimal UI: nearby Macs, connection status, Mac-synced volume, and a wired-earphones hint.
import SwiftUI

struct ContentView: View {
    @ObservedObject var session: Session
    @ObservedObject var browser: Browser
    @ObservedObject var audio: AudioEngine
    @ObservedObject var pairingUI: PairingUI
    let onConnect: (MacEndpoint) -> Void
    let onDisconnect: () -> Void
    let onForget: (PairedPeer) -> Void

    var body: some View {
        NavigationStack {
            List {
                if let np = session.nowPlaying, cardShown {
                    Section {
                        NowPlayingCard(info: np, artwork: session.nowPlayingArtwork, since: session.nowPlayingAt,
                                       volume: session.volume, onCommand: session.sendMediaCommand,
                                       onVolume: session.setVolume)
                            .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
                            .listRowBackground(Color.clear)
                    }
                }

                Section("Status") {
                    Text(statusText)
                    if let mode = session.modeLabel {
                        Text("Mode: \(mode)")
                    }
                    if let rtt = session.rttMs {
                        Text("Round trip: \(rtt) ms")
                    }
                    if !audio.hasWiredOutput {
                        Label("Plug in wired earphones", systemImage: "headphones")
                    }
                    if audio.airPlayRoute {
                        Text("Audio is going to an AirPlay device — pick iPhone in the audio menu").foregroundColor(.red)
                    }
                    if audio.micOn {
                        Text("🎙 Mic in use by Mac").foregroundColor(.red)
                    }
                    if audio.micPending {
                        Text("Mic waiting — unlock iPhone").foregroundColor(.orange)
                    }
                    if let err = session.lastError ?? audio.lastError {
                        Text(err).foregroundColor(.red)
                    }
                    if let note = pairingUI.note {
                        Text(note).foregroundColor(.secondary)
                    }
                    if session.phase != .idle {
                        Button("Disconnect", role: .destructive, action: onDisconnect)
                    }
                }

                // The card carries its own volume slider while it is shown.
                if !cardShown {
                    Section("Volume") {
                        Slider(
                            value: Binding(
                                get: { Double(session.volume) },
                                set: { session.setVolume(Float($0)) }),
                            in: 0...1)
                    }
                }

                Section {
                    Toggle("Echo & noise cancellation", isOn: Binding(
                        get: { audio.callMode },
                        set: { audio.setCallMode($0) }))
                } footer: {
                    Text("On = iPhone echo and noise cancellation, phone-call sound quality. Off = full stereo quality (best with wired earphones). Applies only while the Mac uses the iPhone mic.")
                }

                Section("Macs on Wi-Fi") {
                    if browser.macs.isEmpty {
                        if let f = browser.failure {
                            Text(f).foregroundColor(.red)
                        } else {
                            Text("Searching...").foregroundColor(.secondary)
                        }
                    }
                    ForEach(browser.macs) { mac in
                        macRow(name: mac.name, endpoint: mac)
                    }
                    // Paired Macs that Wi-Fi does not show right now: dimmed, Forget still works.
                    ForEach(offlinePairedMacs, id: \.id) { p in
                        macRow(name: p.name, endpoint: nil)
                    }
                    if !browser.macs.isEmpty, let f = browser.failure {
                        Text(f).foregroundColor(.red)
                    }
                }

                Section {
                    Text("USB: plug the cable in and the Mac connects automatically.")
                        .foregroundColor(.secondary)
                }

                Section {
                    NavigationLink {
                        PermissionsView(browser: browser, session: session)
                    } label: {
                        Label("Permissions", systemImage: "hand.raised.fill")
                    }
                } footer: {
                    Text("What each permission is for, and its status.")
                }
            }
            .navigationTitle("Mac Audio")
            .keepFirstRowBelowNavigationBar()
            .sheet(isPresented: Binding(
                get: { pairingUI.code != nil },
                set: { if !$0 { pairingUI.code = nil } })
            ) {
                PairingSheet(code: pairingUI.code ?? "", onCancel: {
                    pairingUI.code = nil
                    onDisconnect()
                })
            }
        }
    }

    /// The Now Playing card is shown while the Mac reports something playing or paused.
    private var cardShown: Bool {
        guard let np = session.nowPlaying else { return false }
        return np.state != .stopped
    }

    private func pairedPeer(named name: String) -> PairedPeer? {
        pairingUI.pairedMacs.first { $0.name == name }
    }

    /// Paired Macs that the Wi-Fi browser does not show right now.
    private var offlinePairedMacs: [PairedPeer] {
        pairingUI.pairedMacs.filter { p in !browser.macs.contains { $0.name == p.name } }
    }

    /// One Mac row. The Mac the phone is connected to shows a checkmark and is not tappable. Other Macs on Wi-Fi
    /// connect on tap. A paired Mac that Wi-Fi does not show is dimmed. Swipe to forget works on every row.
    private func macRow(name: String, endpoint: MacEndpoint?) -> some View {
        let connected = session.phase != .idle && session.macName == name
        return Group {
            if connected {
                HStack {
                    Text(name)
                    Spacer()
                    if session.phase == .streaming {
                        Label("Connected", systemImage: "checkmark").foregroundColor(.secondary)
                    } else {
                        Text("Connecting...").foregroundColor(.secondary)
                    }
                }
            } else if let endpoint {
                Button {
                    onConnect(endpoint)
                } label: {
                    HStack {
                        Text(name)
                        Spacer()
                        if pairedPeer(named: name) != nil {
                            Text("Paired").foregroundColor(.secondary)
                        }
                    }
                }
            } else {
                HStack {
                    Text(name)
                    Spacer()
                    Text("Not on Wi-Fi")
                }
                .foregroundColor(.secondary)
            }
        }
        .swipeActions {
            if let p = pairedPeer(named: name) {
                Button("Forget this Mac", role: .destructive) { onForget(p) }
            }
        }
    }

    private var statusText: String {
        switch session.phase {
        case .idle:
            return "Not connected"
        case .connecting:
            return "Connecting via \(session.kind ?? "?")..."
        case .streaming:
            return "Connected to \(session.macName ?? "Mac") via \(session.kind ?? "?")"
        }
    }
}

extension View {
    /// Adds top space inside the list's scroll content so the first row starts below the navigation bar
    /// (iOS 17+ API; the project's minimum is iOS 16, where the default inset applies).
    @ViewBuilder
    func keepFirstRowBelowNavigationBar() -> some View {
        if #available(iOS 17, *) {
            self.contentMargins(.top, 8, for: .scrollContent)
        } else {
            self
        }
    }
}

/// Shown while a pairing waits for the Mac's Allow.
struct PairingSheet: View {
    let code: String
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Text("Pair with your Mac").font(.headline)
            Text("Check the Mac shows \(code)")
                .font(.title2.monospacedDigit())
            Text("Click Allow in the Mac menu bar to finish. The code must match on both screens.")
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            ProgressView()
            Button("Cancel", role: .cancel, action: onCancel)
        }
        .padding()
        .presentationDetents([.medium])
    }
}
