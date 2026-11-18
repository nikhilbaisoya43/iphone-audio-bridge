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
                if let np = session.nowPlaying, np.state != .stopped {
                    Section {
                        NowPlayingCard(info: np, artwork: session.nowPlayingArtwork, since: session.nowPlayingAt,
                                       onCommand: session.sendMediaCommand)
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

                Section("Volume") {
                    Slider(
                        value: Binding(
                            get: { Double(session.volume) },
                            set: { session.setVolume(Float($0)) }),
                        in: 0...1)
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
                        Button {
                            onConnect(mac)
                        } label: {
                            HStack {
                                Text(mac.name)
                                Spacer()
                                if pairedPeer(named: mac.name) != nil {
                                    Text("Paired").foregroundColor(.secondary)
                                }
                            }
                        }
                        .swipeActions {
                            if let p = pairedPeer(named: mac.name) {
                                Button("Forget this Mac", role: .destructive) { onForget(p) }
                            }
                        }
                    }
                    if !browser.macs.isEmpty, let f = browser.failure {
                        Text(f).foregroundColor(.red)
                    }
                }

                if !pairingUI.pairedMacs.isEmpty {
                    Section("Paired Macs") {
                        ForEach(pairingUI.pairedMacs, id: \.id) { p in
                            Text(p.name)
                                .swipeActions {
                                    Button("Forget this Mac", role: .destructive) { onForget(p) }
                                }
                        }
                    }
                }

                Section {
                    Text("USB: plug the cable in and the Mac connects automatically.")
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("Mac Audio")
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

    private func pairedPeer(named name: String) -> PairedPeer? {
        pairingUI.pairedMacs.first { $0.name == name }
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
