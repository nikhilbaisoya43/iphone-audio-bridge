// Siri / Shortcuts / Action Button phrases for the Mac controls. The intents are the Live Activity buttons
// (ios-client/Shared/NowPlayingActivity.swift); they run in the app process and act on the current Mac session.
import AppIntents

@available(iOS 17.0, *)
struct AudioBridgeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: PlayPauseIntent(),
                    phrases: ["Play or pause the Mac with \(.applicationName)", "\(.applicationName) play pause"],
                    shortTitle: "Play / Pause", systemImageName: "playpause.fill")
        AppShortcut(intent: NextTrackIntent(),
                    phrases: ["Next track on the Mac with \(.applicationName)", "\(.applicationName) next"],
                    shortTitle: "Next Track", systemImageName: "forward.fill")
        AppShortcut(intent: PreviousTrackIntent(),
                    phrases: ["Previous track on the Mac with \(.applicationName)", "\(.applicationName) previous"],
                    shortTitle: "Previous Track", systemImageName: "backward.fill")
        AppShortcut(intent: VolumeUpIntent(),
                    phrases: ["Turn the Mac up with \(.applicationName)", "\(.applicationName) volume up"],
                    shortTitle: "Volume Up", systemImageName: "speaker.plus.fill")
        AppShortcut(intent: VolumeDownIntent(),
                    phrases: ["Turn the Mac down with \(.applicationName)", "\(.applicationName) volume down"],
                    shortTitle: "Volume Down", systemImageName: "speaker.minus.fill")
    }
}
