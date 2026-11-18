import ApplicationServices
import Foundation

/// Pure text rule for the "Playing on Mac" title. Harness-tested.
enum WindowTitleText {
    /// The window title without the app-name suffix that browsers add:
    /// "Joganiyan - YouTube - Brave" with ["Brave"] -> "Joganiyan - YouTube". Empty titles give nil.
    /// A title that is only the app name is kept, so the suffix is never stripped down to nothing.
    static func clean(_ raw: String?, appNames: [String]) -> String? {
        guard var t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        for name in appNames where !name.isEmpty {
            var stripped = false
            for sep in [" - ", " — ", " – ", " | "] {
                let suffix = sep + name
                if t.count > suffix.count, t.hasSuffix(suffix) {
                    t = String(t.dropLast(suffix.count))
                    stripped = true
                    break
                }
            }
            if stripped { break }
        }
        return t.isEmpty ? nil : t
    }
}

/// Title of the focused window of one app, read with the Accessibility API (official, needs the Accessibility
/// permission). Event-driven: an AXObserver on the app reports a focused-window change, and a title-change
/// notification on the focused window. Nothing polls. Exists only while `start` is in effect; `stop` removes all
/// notifications. Main queue only (the observer's run-loop source is on the main run loop).
final class WindowTitleWatcher {
    /// Main queue. The raw title of the focused (or main) window, after 300 ms without another change.
    /// nil when the window has no title or the app has no window.
    var onTitle: ((String?) -> Void)?

    private static let debounce: TimeInterval = 0.3
    private var pid: pid_t = 0
    private var observer: AXObserver?
    private var appElement: AXUIElement?
    private var window: AXUIElement?
    private var pending: DispatchWorkItem?

    /// Accessibility granted to this app. Without it nothing is observed.
    static var trusted: Bool { AXIsProcessTrusted() }

    private static let focusedWindow = kAXFocusedWindowChangedNotification as String
    private static let titleChanged = kAXTitleChangedNotification as String

    /// Observes `pid` (an app's main process). Calling again with the same pid does nothing.
    func start(pid newPID: pid_t) {
        guard newPID > 0, Self.trusted else { stop(); return }
        if observer != nil, newPID == pid { return }
        stop()
        var created: AXObserver?
        guard AXObserverCreate(newPID, WindowTitleWatcher.callback, &created) == .success, let obs = created else { return }
        let app = AXUIElementCreateApplication(newPID)
        pid = newPID
        observer = obs
        appElement = app
        AXObserverAddNotification(obs, app, Self.focusedWindow as CFString, refcon)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        attachWindow(Self.windowOf(app))
        scheduleRead()
    }

    /// Removes every notification and the run-loop source. Idempotent.
    func stop() {
        pending?.cancel()
        pending = nil
        guard let obs = observer else { return }
        if let w = window { AXObserverRemoveNotification(obs, w, Self.titleChanged as CFString) }
        if let app = appElement { AXObserverRemoveNotification(obs, app, Self.focusedWindow as CFString) }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = nil
        appElement = nil
        window = nil
        pid = 0
    }

    // MARK: - Private

    private var refcon: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

    private static let callback: AXObserverCallback = { _, _, notification, refcon in
        guard let refcon else { return }
        let watcher = Unmanaged<WindowTitleWatcher>.fromOpaque(refcon).takeUnretainedValue()
        watcher.notified(notification as String)
    }

    private func notified(_ name: String) {
        if name == Self.focusedWindow, let app = appElement {
            attachWindow(Self.windowOf(app))
        }
        scheduleRead()
    }

    /// Moves the title-change notification to the new focused window.
    private func attachWindow(_ w: AXUIElement?) {
        guard let obs = observer else { return }
        if let old = window, let new = w, CFEqual(old, new) { return }
        if let old = window { AXObserverRemoveNotification(obs, old, Self.titleChanged as CFString) }
        window = w
        if let new = w { AXObserverAddNotification(obs, new, Self.titleChanged as CFString, refcon) }
    }

    private func scheduleRead() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pending = nil
            self.onTitle?(self.window.flatMap(Self.titleOf))
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.debounce, execute: work)
    }

    /// The focused window, or the main window when no window has focus (an app in the background).
    private static func windowOf(_ app: AXUIElement) -> AXUIElement? {
        element(app, kAXFocusedWindowAttribute) ?? element(app, kAXMainWindowAttribute)
    }

    private static func element(_ e: AXUIElement, _ attribute: String) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attribute as CFString, &ref) == .success, let value = ref,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func titleOf(_ w: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &ref) == .success,
              let s = ref as? String else { return nil }
        return s
    }
}
