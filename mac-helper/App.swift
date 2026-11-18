import SwiftUI

@main
struct MacAudioBridgeApp: App {
    @StateObject private var state = AppState()

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(state: state)
        } label: {
            Image(systemName: "iphone.radiowaves.left.and.right")
        }
        .menuBarExtraStyle(.menu)
    }
}
