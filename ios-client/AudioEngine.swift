// AVAudioSession + AVAudioEngine: Mac audio plays out of the phone (source node).
// Both configurations use the .playAndRecord category, and neither allows AirPlay: AirPlay routes stay out of the
// lock-screen route list, so the Mac cannot be picked there and audio does not loop back to it.
// The phone mic is captured only while the Mac needs it (setMicEnabled): then the session has an input tap.
// Otherwise engine.inputNode is never touched, so iOS shows no recording indicator.
// All methods must be called on the main thread. The render block and mic tap touch only rings and raw pointers.
import AVFoundation
import Combine
import Foundation
import UIKit
import UserNotifications

enum AudioError: Error {
    case format
    case noInput
}

/// Local notification shown when the Mac wants the mic but iOS will not start recording yet.
enum MicNotifier {
    private static let id = "mic-waiting"
    private static var askedOnce = false

    /// Asks for alert/sound permission the first time a pending situation happens (iOS prompts only once anyway).
    static func requestAuthorizationOnce() {
        guard !askedOnce else { return }
        askedOnce = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post() {
        let content = UNMutableNotificationContent()
        content.title = "Mac wants your iPhone mic"
        content.body = "Unlock your iPhone to use it."
        content.sound = .default
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    static func clear() {
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [id])
        center.removePendingNotificationRequests(withIdentifiers: [id])
    }
}

final class AudioEngine: ObservableObject {
    /// Mac -> phone, interleaved stereo Float32 (read by the render thread).
    let speakerRing = PCMRing(capacity: 48_000 * 2)
    /// Phone -> Mac, mono Float32 (written by the mic tap).
    let micRing = PCMRing(capacity: 48_000)

    @Published private(set) var hasWiredOutput = false
    @Published private(set) var lastError: String?
    /// Call mode = .voiceChat + voice processing (AEC/noise suppression, phone-call quality).
    /// Off (default) = .default mode, no processing, full-band stereo. Persisted.
    /// Applies while the mic is on.
    @Published private(set) var callMode: Bool = UserDefaults.standard.bool(forKey: "callMode")
    /// The mic is capturing (record configuration running).
    @Published private(set) var micOn = false
    /// The Mac wants the mic but iOS will not start recording yet (app not active, interruption, or start failed).
    @Published private(set) var micPending = false
    /// Audio is routed to an AirPlay device. Output is muted (the Mac would hear its own audio back), and the UI says why.
    @Published private(set) var airPlayRoute = false

    /// Main thread. Restarts the mic configuration if it is running.
    func setCallMode(_ on: Bool) {
        guard on != callMode else { return }
        callMode = on
        UserDefaults.standard.set(on, forKey: "callMode")
        if wantRunning && micOn { startWithRetry(attempt: 0) }
    }

    /// Playback gain 0...1 as the user or the Mac set it. The render block reads the effective gain from a raw
    /// pointer (no ARC or locks): 0 while the route is AirPlay, otherwise the requested gain.
    var gain: Float {
        get { requestedGain }
        set {
            requestedGain = min(max(newValue, 0), 1)
            applyGain()
        }
    }
    private var requestedGain: Float = 1

    private func applyGain() {
        gainStore.pointee = airPlayRoute ? 0 : requestedGain
    }

    private static let maxFrames = 4096
    private let gainStore: UnsafeMutablePointer<Float>
    private let scratch: UnsafeMutablePointer<Float>
    private let avSession = AVAudioSession.sharedInstance()
    private var engine = AVAudioEngine()
    /// True when the current engine's inputNode was touched (voice processing or tap). Only then
    /// is inputNode used when the engine is discarded.
    private var engineTouchedInput = false
    /// True when the current engine was built with the mic tap (set after a successful start).
    private var engineHasMic = false
    private var source: AVAudioSourceNode?
    private var wantRunning = false
    private var micWanted = false       // the Mac wants the mic (setMicEnabled)
    private var micNotified = false     // the unlock notification is posted for the current pending episode
    private var micFailedRoute: String? // input route when the last mic attempt failed (route-change retry guard)
    private var micBackoffStep = 0      // index into the 3 -> 6 -> 12 -> 30 s retry schedule
    private var observers: [NSObjectProtocol] = []

    init() {
        gainStore = .allocate(capacity: 1)
        gainStore.initialize(to: 1)
        let scratchCount = AudioEngine.maxFrames * IAB.speakerChannels
        scratch = .allocate(capacity: scratchCount)
        scratch.initialize(repeating: 0, count: scratchCount)
        observeSystem()
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        gainStore.deallocate()
        scratch.deallocate()
    }

    /// Starts playback-only. The mic stays off until setMicEnabled(true).
    func start() {
        wantRunning = true
        micWanted = false
        lastError = nil
        micFailedRoute = nil
        micBackoffStep = 0
        cancelMicRetry()
        startWithRetry(attempt: 0)
    }

    /// Main thread. true: capture the mic as soon as iOS allows it (permission, app active).
    /// false: back to playback-only. Playback keeps running in both cases.
    func setMicEnabled(_ on: Bool) {
        let changed = on != micWanted
        micWanted = on
        guard wantRunning else { return }
        if !on {
            cancelMicRetry()
            micBackoffStep = 0
            setPending(false)
            if micOn { startWithRetry(attempt: 0) }
            return
        }
        guard !micOn else { return }
        // The Mac repeats .mode; a repeat that changes nothing must not start another mic attempt.
        if !changed && (micPending || micRetryWork != nil) { return }
        cancelMicRetry()
        micBackoffStep = 0
        tryMic()
    }

    /// Call when the app becomes active. A mic request that is still wanted but not running is retried now.
    func appDidBecomeActive() {
        guard wantRunning, micWanted, !micOn else { return }
        cancelMicRetry()
        micBackoffStep = 0
        tryMic()
    }

    private var micAllowedNow: Bool {
        micWanted && avSession.recordPermission == .granted && isActive
    }

    private var isActive: Bool {
        UIApplication.shared.applicationState == .active
    }

    /// Mic wanted and not running: start it if iOS allows, otherwise ask for permission or wait for the app to be active.
    private func tryMic() {
        switch avSession.recordPermission {
        case .granted:
            if isActive {
                startWithRetry(attempt: 0)
            } else {
                setPending(true)            // iOS will not start recording from the background or lock screen
                ensurePlayback()
            }
        case .denied:
            lastError = "Microphone is off for Audio Bridge (Settings > Audio Bridge > Microphone). Playing Mac audio only."
            setPending(false)
            ensurePlayback()
        default:
            if isActive {
                avSession.requestRecordPermission { [weak self] ok in
                    DispatchQueue.main.async {
                        guard let self = self, self.wantRunning, self.micWanted else { return }
                        if !ok { self.lastError = "Microphone permission denied. Playing Mac audio only." }
                        self.startWithRetry(attempt: 0)
                    }
                }
            } else {
                setPending(true)
                ensurePlayback()
            }
        }
    }

    private func ensurePlayback() {
        if !engine.isRunning { startWithRetry(attempt: 0) }
    }

    /// on = true: the mic is wanted but not running. The unlock notification is posted only when the app is
    /// not active (and once per pending episode). notify = false: flag only (e.g. during an interruption).
    private func setPending(_ on: Bool, notify: Bool = true) {
        if on {
            micPending = true
            if notify && !isActive && !micNotified {
                micNotified = true
                MicNotifier.requestAuthorizationOnce()
                MicNotifier.post()
            }
        } else if micPending || micNotified {
            micPending = false
            micNotified = false
            MicNotifier.clear()
        }
    }

    private var retryWork: DispatchWorkItem?
    private var micRetryWork: DispatchWorkItem?

    /// The mic input often reports 0 Hz for a moment after a route change (earphones in/out,
    /// cable unplugged). Retry a few times within this attempt. If the mic still isn't there, run playback-only
    /// (once) and retry the mic later: on route change, when the app becomes active, or on the backoff timer.
    private func startWithRetry(attempt: Int) {
        retryWork?.cancel()
        guard wantRunning else { return }
        let mic = micAllowedNow
        do {
            try build(mic: mic)
            micOn = mic
            if mic {
                micFailedRoute = nil
                micBackoffStep = 0
                cancelMicRetry()
            }
            if mic || !micWanted { lastError = nil }
            setPending(micWanted && !mic && !isActive && avSession.recordPermission != .denied)
        } catch {
            if mic && attempt < 5 {
                schedule(after: 0.4) { [weak self] in self?.startWithRetry(attempt: attempt + 1) }
                return
            }
            do {
                try build(mic: false)
            } catch {
                micOn = false
                lastError = "Audio start failed: \(error)"
                schedule(after: 3) { [weak self] in self?.startWithRetry(attempt: 0) }
                return
            }
            micOn = false
            if mic {
                micFailedRoute = routeKey
                lastError = "Mic unavailable (\(error)). Playing Mac audio."
                setPending(false)           // the app is active here: no unlock notification
                scheduleMicBackoff()
            } else {
                setPending(micWanted && !isActive && avSession.recordPermission != .denied)
            }
        }
    }

    private func schedule(after s: Double, _ f: @escaping () -> Void) {
        let w = DispatchWorkItem(block: f)
        retryWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: w)
    }

    /// Identifies the input route (ports and UIDs) so a failed mic is not retried for our own category change.
    private var routeKey: String {
        avSession.currentRoute.inputs.map { "\($0.portType.rawValue)|\($0.uid)" }.joined(separator: ",")
    }

    private func cancelMicRetry() {
        micRetryWork?.cancel()
        micRetryWork = nil
    }

    /// Next mic retry in the 3 -> 6 -> 12 -> 30 s schedule (30 s after that).
    private func scheduleMicBackoff() {
        let steps: [Double] = [3, 6, 12, 30]
        let delay = steps[min(micBackoffStep, steps.count - 1)]
        micBackoffStep += 1
        armMicRetry(after: delay)
    }

    /// One pending mic retry. Only while the app is active: a suspended app gets its retry from didBecomeActive.
    private func armMicRetry(after delay: Double) {
        cancelMicRetry()
        guard wantRunning, micWanted, !micOn, isActive else { return }
        let w = DispatchWorkItem { [weak self] in
            self?.micRetryWork = nil
            self?.tryMic()
        }
        micRetryWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }

    /// Route change: retry the mic at once, but only for real device changes and only if the input route differs
    /// from the one where the mic last failed.
    private func routeChanged(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        switch reason {
        case .newDeviceAvailable, .oldDeviceUnavailable, .wakeFromSleep, .routeConfigurationChange:
            break
        default:
            return          // our own category/override changes must not start a retry loop
        }
        guard wantRunning, micWanted, !micOn, routeKey != micFailedRoute else { return }
        micBackoffStep = 0
        armMicRetry(after: 0.3)
    }

    /// Stops the engine and releases the audio session.
    func stop() {
        wantRunning = false
        micWanted = false
        micOn = false
        cancelMicRetry()
        micBackoffStep = 0
        micFailedRoute = nil
        setPending(false)
        retryWork?.cancel()
        discardEngine()
        try? avSession.setActive(false, options: [.notifyOthersOnDeactivation])
        if airPlayRoute {
            airPlayRoute = false
            applyGain()
        }
    }

    // MARK: - Build

    /// mic = true: .playAndRecord with the input tap. mic = false: the same category without a mic (playback-only),
    /// inputNode untouched. Both add .defaultToSpeaker so a phone without earphones uses the loudspeaker, not the
    /// quiet receiver. Neither allows AirPlay (no .allowAirPlay), so no AirPlay loop.
    private func build(mic: Bool) throws {
        discardEngine()     // stops the old graph first (removes its tap if it had one)
        if mic {
            try avSession.setCategory(.playAndRecord, mode: callMode ? .voiceChat : .default,
                                      options: [.allowBluetoothA2DP, .defaultToSpeaker])
        } else {
            try avSession.setCategory(.playAndRecord, mode: .default,
                                      options: [.allowBluetoothA2DP, .defaultToSpeaker])
        }
        try avSession.setPreferredSampleRate(IAB.sampleRate)
        // 20 ms IO buffer when voice processing is off (fewer wakeups); keep 10 ms with voice processing.
        try avSession.setPreferredIOBufferDuration(callMode ? 0.01 : 0.02)
        try avSession.setActive(true)

        let eng = engine
        if mic {
            engineTouchedInput = true
            // Must be set before any node is connected or the engine is started.
            if callMode { try eng.inputNode.setVoiceProcessingEnabled(true) }
        }
        try buildPlayback(on: eng)
        if mic { try buildMic(on: eng) }
        try eng.start()
        engineHasMic = mic
        updateRouteState()
    }

    private func buildPlayback(on eng: AVAudioEngine) throws {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: IAB.sampleRate,
            channels: AVAudioChannelCount(IAB.speakerChannels),
            interleaved: false) else { throw AudioError.format }

        // Locals only: the render block must not capture self.
        let ring = speakerRing
        let scratch = self.scratch
        let gainPtr = gainStore
        let maxFrames = AudioEngine.maxFrames

        let node = AVAudioSourceNode(format: format) { _, _, frameCount, abl -> OSStatus in
            let list = UnsafeMutableAudioBufferListPointer(abl)
            guard list.count >= 2,
                  let lraw = list[0].mData,
                  let rraw = list[1].mData else {
                // Cannot write stereo: silence whatever channel memory was handed to us.
                for b in list {
                    if let p = b.mData {
                        p.assumingMemoryBound(to: Float.self).update(repeating: 0, count: Int(b.mDataByteSize) / MemoryLayout<Float>.size)
                    }
                }
                return 0
            }
            let l = lraw.assumingMemoryBound(to: Float.self)
            let r = rraw.assumingMemoryBound(to: Float.self)
            // Every requested frame gets a sample: frames beyond the scratch size or the buffer are silence.
            let cap = min(Int(list[0].mDataByteSize), Int(list[1].mDataByteSize)) / MemoryLayout<Float>.size
            let total = min(Int(frameCount), cap)
            let frames = min(total, maxFrames)
            _ = ring.read(into: scratch, count: frames * 2, realtime: true)
            let g = gainPtr.pointee
            var i = 0
            while i < frames {
                l[i] = scratch[2 * i] * g
                r[i] = scratch[2 * i + 1] * g
                i += 1
            }
            while i < total {
                l[i] = 0
                r[i] = 0
                i += 1
            }
            return 0
        }

        eng.attach(node)
        eng.connect(node, to: eng.mainMixerNode, format: format)
        source = node
    }

    private func buildMic(on eng: AVAudioEngine) throws {
        let input = eng.inputNode
        let inFmt = input.outputFormat(forBus: 0)
        guard inFmt.sampleRate > 0, inFmt.channelCount > 0 else { throw AudioError.noInput }

        guard let mono = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: IAB.sampleRate,
            channels: AVAudioChannelCount(IAB.micChannels),
            interleaved: false) else { throw AudioError.format }

        let direct = inFmt.sampleRate == IAB.sampleRate
            && inFmt.channelCount == 1
            && inFmt.commonFormat == .pcmFormatFloat32
            && !inFmt.isInterleaved
        let converter: AVAudioConverter? = direct ? nil : AVAudioConverter(from: inFmt, to: mono)
        if !direct && converter == nil { throw AudioError.format }

        guard let outBuf = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 8192) else { throw AudioError.format }

        let ring = micRing
        input.installTap(onBus: 0, bufferSize: 1024, format: inFmt) { buffer, _ in
            if let conv = converter {
                _ = convertOnce(conv, to: outBuf, from: buffer)
                guard let ch = outBuf.floatChannelData, outBuf.frameLength > 0 else { return }
                _ = ring.write(ch[0], count: Int(outBuf.frameLength), realtime: true)
            } else if let ch = buffer.floatChannelData {
                _ = ring.write(ch[0], count: Int(buffer.frameLength), realtime: true)
            }
        }
    }

    /// Replaces the engine with a fresh instance so notifications from the old one are ignored.
    /// inputNode is touched only if the old engine used it (tap or voice processing).
    private func discardEngine() {
        let old = engine
        let touchedInput = engineTouchedInput
        engine = AVAudioEngine()
        engineTouchedInput = false
        engineHasMic = false
        if touchedInput { old.inputNode.removeTap(onBus: 0) }
        old.stop()
        source = nil
    }

    private var recoverWork: DispatchWorkItem?

    /// Coalesces bursts of route/config notifications (voice processing itself fires one right
    /// after start) into a single recovery 300 ms later.
    private func scheduleRecover() {
        recoverWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.recover() }
        recoverWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
    }

    /// Restarts the engine after interruption, route change or engine reconfiguration (if the user
    /// still wants audio). First tries to restart the SAME engine (graph and tap stay valid);
    /// only rebuilds when that fails. Rebuilding on every config change caused an endless
    /// rebuild loop (each new engine fires its own config change).
    private func recover() {
        guard wantRunning, !engine.isRunning else { return }
        // The Mac stopped wanting the mic during an interruption: rebuild playback-only instead of resuming the tap.
        if engineHasMic && !micWanted { startWithRetry(attempt: 0); return }
        do {
            try avSession.setActive(true)
            engine.prepare()
            try engine.start()
            // The tap survives a restart of the same engine. micOn was cleared when an interruption began.
            micOn = engineHasMic
            if micOn { setPending(false) }
            updateRouteState()
            return
        } catch {
            startWithRetry(attempt: 0)
        }
    }

    /// Output route checks, on every route change and after each start: wired earphones, and the AirPlay safety net.
    private func updateRouteState() {
        let outputs = avSession.currentRoute.outputs
        hasWiredOutput = outputs.contains { [.headphones, .usbAudio, .lineOut].contains($0.portType) }
        let airPlay = outputs.contains { $0.portType == .airPlay }
        if airPlay != airPlayRoute {
            airPlayRoute = airPlay
            applyGain()
        }
    }

    // MARK: - System notifications (delivered on the main queue)

    private func observeSystem() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification,
                                        object: nil, queue: .main) { [weak self] note in
            self?.handleInterruption(note)
        })
        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification,
                                        object: nil, queue: .main) { [weak self] note in
            self?.updateRouteState()
            self?.scheduleRecover()
            self?.routeChanged(note)
        })
        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                        object: nil, queue: .main) { [weak self] _ in
            // The audio server restarted: every engine, node and session object is stale.
            // A full rebuild in the current configuration (playback-only or record) through the normal start path.
            self?.startWithRetry(attempt: 0)
        })
        observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange,
                                        object: nil, queue: .main) { [weak self] note in
            guard let self = self, let e = note.object as? AVAudioEngine, e === self.engine else { return }
            self.scheduleRecover()
        })
    }

    private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let kind = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        if kind == .began {
            // A call or Siri takes the mic: show it off until the interruption ends. The Mac still wants it,
            // so the pending flag stays, but no unlock notification (the phone is not locked).
            micOn = false
            setPending(micWanted, notify: false)
            return
        }
        // Engine stops by itself when an interruption begins; resume as soon as the system says it ended.
        scheduleRecover()
    }
}
