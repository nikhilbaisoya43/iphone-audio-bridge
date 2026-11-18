import AppKit
import ServiceManagement
import SwiftUI

/// Menu bar dropdown: status, Mode, Disconnect / Reconnect, Launch at login, Quit.
struct MenuBarView: View {
    @ObservedObject var state: AppState

    var body: some View {
        Group {
            Text(state.statusLine)
            if state.usingFallback {
                Text("Old driver — reinstall to remove the mic dot")
            }

            if state.connection != nil {
                if let p = state.profile {
                    Text("Profile: \(p.label) (\(p.bufferMs) ms)")
                }
                if state.sendingAudio {
                    Text("Sending Mac audio to iPhone")
                }
                if state.micNeeded {
                    Text("iPhone mic in use")
                }
                Button("Disconnect") { state.disconnect() }
            }

            if state.userDisconnected {
                Button("Reconnect") { state.reconnect() }
            }

            if let prompt = state.pairingPrompt {
                Divider()
                Text("Pair \"\(prompt.peerName)\"? Code \(prompt.code)")
                Button("Allow") { state.decidePairing(true) }
                Button("Deny") { state.decidePairing(false) }
            }

            if let note = state.notice {
                Text(note)
            }

            Divider()

            Text("Paired iPhones")
            if state.pairedPeers.isEmpty {
                Text("None yet")
            }
            ForEach(state.pairedPeers, id: \.id) { peer in
                Button("Forget \(peer.name)") { state.forget(peer) }
            }

            Divider()

            Picker("Mode", selection: Binding(
                get: { state.latencyChoice },
                set: { state.setLatencyChoice($0) }
            )) {
                ForEach(LatencyChoice.allCases, id: \.self) { choice in
                    Text(choice.title).tag(choice)
                }
            }

            Divider()

            Toggle("Launch at login", isOn: Binding(
                get: { state.launchAtLogin },
                set: { state.setLaunchAtLogin($0) }
            ))
            if state.loginNeedsApproval {
                Text("Approve in System Settings → Login Items")
                Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
            }

            Divider()

            Button("Quit MacAudioBridge") {
                state.disconnect()          // bye is written before the transport closes
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        }
        .onAppear { state.refreshLoginItem() }
    }
}
