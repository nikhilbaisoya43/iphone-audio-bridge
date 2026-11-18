import AppKit
import SwiftUI

/// Menu bar dropdown: status, Mode, Disconnect, Launch at login, Quit.
struct MenuBarView: View {
    @ObservedObject var state: AppState

    var body: some View {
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

        Divider()

        Button("Quit MacAudioBridge") {
            state.disconnect()
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}
