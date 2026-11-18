// Harness for the Mac mic / speaker choice. Compiled against the REAL mac-helper/DefaultDevicePlan.swift (pure logic).
// The CoreAudio glue (SystemDefaults.swift) is gated by the build and by the device checks in the report.
import Foundation

var failures = 0
var passes = 0
func check(_ cond: Bool, _ msg: String) {
    print((cond ? "PASS " : "FAIL ") + msg)
    if cond { passes += 1 } else { failures += 1 }
}

let pub = "com.hasslefree.iphoneaudio.public"
let builtIn = "BuiltInMicrophone"
let builtInOut = "BuiltInSpeakers"
let usb = "USBHeadset"
let all: Set<String> = [pub, builtIn, builtInOut, usb]
let exists: (String) -> Bool = { all.contains($0) }
let none: (String) -> Bool = { _ in false }

typealias D = DefaultDevices
let before = D(input: builtIn, output: builtInOut, systemOutput: builtInOut)     // remembered at session start
let macSwitched = D(input: pub, output: pub, systemOutput: pub)                 // macOS moved everything to the iPhone
let untouched = D(input: nil, output: nil, systemOutput: nil)

func apply(_ mic: MicChoice, _ spk: SpeakerChoice, prev: D = before, cur: D, revert: Bool, exists ex: (String) -> Bool = exists) -> D {
    DefaultDevicePlan.apply(mic: mic, speaker: spk, previous: prev, current: cur, publicUID: pub, revertOnly: revert, exists: ex)
}

// MARK: Session start

check(apply(.iPhone, .iPhone, cur: before, revert: false) == D(input: pub, output: pub, systemOutput: pub),
      "start, iPhone + iPhone: all three defaults go to the public device")
check(apply(.iPhone, .iPhone, cur: macSwitched, revert: false) == untouched,
      "start, iPhone + iPhone, already on the iPhone: nothing to set")
check(apply(.thisMac, .thisMac, cur: before, revert: false) == untouched,
      "start, This Mac + This Mac, macOS did not switch: nothing to do")
check(apply(.ask, .iPhone, cur: before, revert: false) == D(input: nil, output: pub, systemOutput: pub),
      "start, Ask: the mic is left to macOS until answered, the speaker still follows its choice")

// MARK: The listener: macOS switched to the iPhone by itself

check(apply(.thisMac, .iPhone, cur: macSwitched, revert: true) == D(input: builtIn, output: nil, systemOutput: nil),
      "macOS auto-switched the input to the iPhone while the choice is This Mac: switched back to the remembered mic")
check(apply(.thisMac, .thisMac, cur: macSwitched, revert: true) == D(input: builtIn, output: builtInOut, systemOutput: builtInOut),
      "This Mac for mic and speaker: every switched default goes back to the remembered device")
check(apply(.iPhone, .iPhone, cur: D(input: builtIn, output: builtInOut, systemOutput: builtInOut), revert: true) == untouched,
      "iPhone choice: the listener never fights a user who picked another device")
check(apply(.ask, .thisMac, cur: macSwitched, revert: true) == D(input: nil, output: builtInOut, systemOutput: builtInOut),
      "Ask is undecided, so the input is not reverted; the speaker still is")
check(apply(.thisMac, .thisMac, cur: D(input: usb, output: usb, systemOutput: usb), revert: true) == untouched,
      "the user picked USB during the session: not reverted")

// MARK: Answers to the Ask question

check(apply(.iPhone, .iPhone, cur: before, revert: false).input == pub, "answer Yes (iPhone): the input goes to the iPhone")
check(apply(.thisMac, .iPhone, cur: macSwitched, revert: false).input == builtIn, "answer No (This Mac): the input goes back")
check(apply(.thisMac, .iPhone, prev: D(input: nil, output: nil, systemOutput: nil), cur: macSwitched, revert: false).input == nil,
      "answer No with no remembered input: nothing to restore, macOS keeps its choice")

// MARK: Previous device vanished or was the iPhone itself

check(apply(.thisMac, .thisMac, cur: macSwitched, revert: true, exists: none) == untouched,
      "the remembered device is gone: nothing is switched back to it")
check(apply(.thisMac, .thisMac, prev: D(input: pub, output: pub, systemOutput: pub), cur: macSwitched, revert: true) == untouched,
      "a remembered default that was the iPhone itself (left over) is never restored")

// MARK: Session end

check(DefaultDevicePlan.restoreOnEnd(previous: before, current: macSwitched, publicUID: pub, exists: exists)
      == D(input: builtIn, output: builtInOut, systemOutput: builtInOut),
      "end: defaults still on the iPhone go back to the remembered devices")
check(DefaultDevicePlan.restoreOnEnd(previous: before, current: macSwitched, publicUID: pub, exists: none) == untouched,
      "restore on end when the previous device vanished: leave as is")
check(DefaultDevicePlan.restoreOnEnd(previous: before, current: D(input: usb, output: pub, systemOutput: usb),
                                     publicUID: pub, exists: exists) == D(input: nil, output: builtInOut, systemOutput: nil),
      "end: a default the user changed to USB is left alone, the one still on the iPhone is restored")
check(DefaultDevicePlan.restoreOnEnd(previous: before, current: before, publicUID: pub, exists: exists) == untouched,
      "end: nothing points at the iPhone, nothing to restore")

// MARK: Per-app choices are not part of the model: the plan has exactly the three system defaults

check(D(input: nil, output: nil, systemOutput: nil) == untouched, "the plan has only input, output and system output")
check(MicChoice(rawValue: "thisMac") == .thisMac && SpeakerChoice(rawValue: "iPhone") == .iPhone
      && MicChoice(rawValue: "bogus") == nil, "stored raw values round-trip; an unknown value is rejected")

print("HARNESS RESULT: \(failures == 0 ? "ALL PASS" : "\(failures) FAILED") (\(passes) passed)")
exit(failures == 0 ? 0 : 1)
