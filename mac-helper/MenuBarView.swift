import AppKit
import SwiftUI

/// Menu bar dropdown: status, Disconnect, Launch at login, Quit.
struct MenuBarView: View {
    @ObservedObject var state: AppState

    var body: some View {
        Text(state.statusLine)

        if state.connection != nil {
            Button("Disconnect") { state.disconnect() }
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
