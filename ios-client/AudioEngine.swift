// AVAudioSession + AVAudioEngine: Mac audio plays out of the phone (source node), phone mic is sent to the Mac (tap).
// All methods must be called on the main thread. The render block and mic tap touch only rings and raw pointers.
import AVFoundation
import Combine
import Foundation

enum AudioError: Error {
    case format
    case noInput
}

final class AudioEngine: ObservableObject {
    /// Mac -> phone, interleaved stereo Float32 (read by the render thread).
    let speakerRing = PCMRing(capacity: 48_000 * 2)
    /// Phone -> Mac, mono Float32 (written by the mic tap).
    let micRing = PCMRing(capacity: 48_000)

    @Published private(set) var hasWiredOutput = false
    @Published private(set) var lastError: String?

    /// Playback gain 0...1. Stored behind a raw pointer so the render block reads it without ARC or locks.
    var gain: Float {
        get { gainStore.pointee }
        set { gainStore.pointee = min(max(newValue, 0), 1) }
    }

    private static let maxFrames = 4096
    private let gainStore: UnsafeMutablePointer<Float>
    private let scratch: UnsafeMutablePointer<Float>
    private let avSession = AVAudioSession.sharedInstance()
    private var engine = AVAudioEngine()
    private var source: AVAudioSourceNode?
    private var wantRunning = false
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

    /// Configures the session and starts the engine. Errors are published in `lastError`.
    func start() {
        wantRunning = true
        lastError = nil
        do {
            try buildAndStart()
        } catch {
            lastError = "Audio start failed: \(error)"
        }
    }

    /// Stops the engine and releases the audio session.
    func stop() {
        wantRunning = false
        discardEngine()
        try? avSession.setActive(false, options: [.notifyOthersOnDeactivation])
    }

    // MARK: - Build

    private func buildAndStart() throws {
        try avSession.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth])
        try avSession.setPreferredSampleRate(IAB.sampleRate)
        try avSession.setPreferredIOBufferDuration(0.01)
        try avSession.setActive(true)

        discardEngine()
        let eng = engine
        // Must be set before any node is connected or the engine is started.
        try eng.inputNode.setVoiceProcessingEnabled(true)
        try buildPlayback(on: eng)
        try buildMic(on: eng)
        try eng.start()
        updateWiredState()
    }

    private func buildPlayback(on eng: AVAudioEngine) throws {
        let fmt: AVAudioFormat? = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: IAB.sampleRate,
            channels: AVAudioChannelCount(IAB.speakerChannels),
            interleaved: false)
        guard let format = fmt else { throw AudioError.format }

        // Locals only: the render block must not capture self.
        let ring = speakerRing
        let scratch = self.scratch
        let gainPtr = gainStore
        let maxFrames = AudioEngine.maxFrames

        let node = AVAudioSourceNode(format: format) { _, _, frameCount, abl -> OSStatus in
            let list = UnsafeMutableAudioBufferListPointer(abl)
            guard list.count >= 2,
                  let lp = list[0].mData,
                  let rp = list[1].mData else { return 0 }
            let cap = min(Int(list[0].mDataByteSize), Int(list[1].mDataByteSize)) / MemoryLayout<Float>.size
            let frames = min(Int(frameCount), maxFrames, cap)
            _ = ring.read(into: scratch, count: frames * 2, realtime: true)
            let l = lp.assumingMemoryBound(to: Float.self)
            let r = rp.assumingMemoryBound(to: Float.self)
            let g = gainPtr.pointee
            var i = 0
            while i < frames {
                l[i] = scratch[2 * i] * g
                r[i] = scratch[2 * i + 1] * g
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

        let monoOpt: AVAudioFormat? = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: IAB.sampleRate,
            channels: AVAudioChannelCount(IAB.micChannels),
            interleaved: false)
        guard let mono = monoOpt else { throw AudioError.format }

        let direct = inFmt.sampleRate == IAB.sampleRate
            && inFmt.channelCount == 1
            && inFmt.commonFormat == .pcmFormatFloat32
            && !inFmt.isInterleaved
        let converter: AVAudioConverter? = direct ? nil : AVAudioConverter(from: inFmt, to: mono)
        if !direct && converter == nil { throw AudioError.format }

        let outOpt: AVAudioPCMBuffer? = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 8192)
        guard let outBuf = outOpt else { throw AudioError.format }

        let ring = micRing
        input.installTap(onBus: 0, bufferSize: 1024, format: inFmt) { buffer, _ in
            if let conv = converter {
                var err: NSError?
                var fed = false
                _ = conv.convert(to: outBuf, error: &err) { _, status in
                    if fed {
                        status.pointee = .noDataNow
                        return nil
                    }
                    fed = true
                    status.pointee = .haveData
                    return buffer
                }
                guard let ch = outBuf.floatChannelData, outBuf.frameLength > 0 else { return }
                _ = ring.write(ch[0], count: Int(outBuf.frameLength), realtime: true)
            } else if let ch = buffer.floatChannelData {
                _ = ring.write(ch[0], count: Int(buffer.frameLength), realtime: true)
            }
        }
    }

    /// Replaces the engine with a fresh instance so notifications from the old one are ignored.
    private func discardEngine() {
        let old = engine
        engine = AVAudioEngine()
        old.inputNode.removeTap(onBus: 0)
        old.stop()
        source = nil
    }

    /// Restarts the engine after interruption, route change or engine reconfiguration (if the user still wants audio).
    private func recover() {
        guard wantRunning, !engine.isRunning else { return }
        do {
            try buildAndStart()
        } catch {
            lastError = "Audio restart failed: \(error)"
        }
    }

    private func updateWiredState() {
        let wired: [AVAudioSession.Port] = [.headphones, .usbAudio, .lineOut]
        hasWiredOutput = avSession.currentRoute.outputs.contains { wired.contains($0.portType) }
    }

    // MARK: - System notifications (delivered on the main queue)

    private func observeSystem() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification,
                                        object: nil, queue: .main) { [weak self] note in
            self?.handleInterruption(note)
        })
        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification,
                                        object: nil, queue: .main) { [weak self] _ in
            self?.updateWiredState()
            self?.recover()
        })
        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                        object: nil, queue: .main) { [weak self] _ in
            self?.discardEngine()
            self?.recover()
        })
        observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange,
                                        object: nil, queue: .main) { [weak self] note in
            guard let self = self, let e = note.object as? AVAudioEngine, e === self.engine else { return }
            self.recover()
        })
    }

    private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let kind = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        // Engine stops by itself when an interruption begins; resume as soon as the system says it ended.
        if kind == .ended {
            recover()
        }
    }
}
