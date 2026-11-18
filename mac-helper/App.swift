import SwiftUI

@main
struct MacAudioBridgeApp: App {
    @StateObject private var state = AppState()

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(state: state)
        } label: {
            Image(systemName: state.menuIconName)
        }
        .menuBarExtraStyle(.window)
    }
}
