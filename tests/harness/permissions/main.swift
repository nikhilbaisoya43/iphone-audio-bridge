// Harness for the permission rows. Compiled against the REAL shared/Permissions.swift (pure logic).
// The status reads (AVAudioApplication, UNUserNotificationCenter, AXIsProcessTrusted, ...) are gated by the build.
import Foundation

var failures = 0
var passes = 0
func check(_ cond: Bool, _ msg: String) {
    print((cond ? "PASS " : "FAIL ") + msg)
    if cond { passes += 1 } else { failures += 1 }
}

typealias P = PermissionStatus

// Buttons: the prompt only on tap and only while the system can still show it.
check(P.granted.action(canPrompt: true) == .none, "granted: no button")
check(P.notAsked.action(canPrompt: true) == .request, "not asked + prompt available: Allow")
check(P.notAsked.action(canPrompt: false) == .openSettings, "not asked, no prompt API: Open Settings")
check(P.denied.action(canPrompt: true) == .openSettings, "denied: never re-prompt, Open Settings")
check(P.unknown.action(canPrompt: true) == .openSettings, "unknown (Local Network): Open Settings")
check(P.needsApproval.action(canPrompt: true) == .openSettings, "login item needs approval: Open Settings")
check(P.off.action(canPrompt: true) == .none, "login item off by choice: no button")
check(PermissionAction.request.title == "Allow…" && PermissionAction.openSettings.title == "Open Settings",
      "button titles")

// Labels are distinct for every state the user can act on.
let states: [P] = [.granted, .denied, .notAsked, .unknown, .needsApproval]
check(Set(states.map(\.label)).count == states.count, "labels are distinct")
check(P.granted.label == "Allowed" && P.denied.label == "Not allowed" && P.notAsked.label == "Not asked yet",
      "main labels")

// Automation (AEDeterminePermissionToAutomateTarget) codes.
check(P.automation(0) == .granted, "noErr = allowed")
check(P.automation(-1743) == .denied, "errAEEventNotPermitted = denied")
check(P.automation(-1744) == .notAsked, "errAEEventWouldRequireUserConsent = not asked")
check(P.automation(-600) == .unknown, "procNotFound (app not running) = cannot tell")

// Local Network: no status API.
check(P.localNetwork(blocked: true, reachedPeer: true) == .denied, "policy-denied error wins")
check(P.localNetwork(blocked: false, reachedPeer: true) == .granted, "a Mac found = allowed")
check(P.localNetwork(blocked: false, reachedPeer: false) == .unknown, "nothing found yet = cannot tell")

// Summary line.
check(P.summary([.granted, .unknown, .off]) == "All set", "unknown and off are not problems")
check(P.summary([.granted, .denied]) == "1 needs attention", "one problem")
check(P.summary([.notAsked, .needsApproval, .denied]) == "3 need attention", "several problems")

print("HARNESS RESULT: \(failures == 0 ? "ALL PASS" : "\(failures) FAILED") (\(passes) passed)")
exit(failures == 0 ? 0 : 1)
