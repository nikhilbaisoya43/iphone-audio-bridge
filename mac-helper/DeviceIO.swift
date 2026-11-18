import AudioToolbox
import CoreAudio
import Foundation

/// Thread-safe "may the speaker pull run now" flag. Main queue opens it; the tick queue reads it.
final class PullGate {
    private let lock = NSLock()
    private var openUntil: TimeInterval = 0   // systemUptime seconds; .infinity = open while the device runs

    func open(until t: TimeInterval) {
        lock.lock()
        openUntil = t
        lock.unlock()
    }

    func isOpen(now: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return now < openUntil
    }
}

/// Talks to the driver's hidden "Bridge (Internal)" device and to the public "iPhone Speaker & Mic" device.
/// Property transport (normal): audio moves via PropertyAudio ('pcmo'/'pcmi'); no input stream is opened.
/// Fallback (old driver only): the IOProc below moves the same audio, and opens the internal input.
/// Internal input  (2ch Float32 48k) = Mac system audio going to the phone  -> speakerRing
/// Internal output (1ch Float32 48k) = phone mic going into Mac apps        <- micRing
final class DeviceIO {
    static let internalUID = "com.hasslefree.iphoneaudio.internal"
    static let publicUID = "com.hasslefree.iphoneaudio.public"
    static let connSelector: AudioObjectPropertySelector = 0x636F_6E6E   // 'conn'
    static let miusSelector: AudioObjectPropertySelector = 0x6D69_7573   // 'mius' (read-only, "1"/"0")
    static let ltcySelector: AudioObjectPropertySelector = 0x6C74_6379   // 'ltcy' (frames, read/write)

    let speakerRing = PCMRing(capacity: 48_000 * 2)
    let micRing = PCMRing(capacity: 48_000)

    private static let stereoCap = 16_384   // floats (8192 stereo frames)
    private static let monoCap = 8_192      // floats

    // Preallocated scratch for the IOProc (no allocation on the audio thread).
    private let stereoScratch = UnsafeMutablePointer<Float>.allocate(capacity: DeviceIO.stereoCap)
    private let monoScratch = UnsafeMutablePointer<Float>.allocate(capacity: DeviceIO.monoCap)

    private var ioDevice = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var deviceListBlock: AudioObjectPropertyListenerBlock?

    /// Written on the main queue, read on the session tick queue: whether Mac audio may be pulled ('pcmo').
    let speakerGate = PullGate()

    // Session-scoped state. The public device's "running somewhere" state drives everything:
    // - property transport (driver has 'pcmo'/'pcmi'): no IOProc at all; only `sending` and `speakerGate` follow it.
    // - fallback (old driver): the loopback IOProc runs while the public device runs. This is the only
    //   path that opens the internal device's input stream, which is what lights the macOS mic dot.
    private var sessionActive = false
    private var ioProcEnabled = true          // set by beginSession: true = fallback IOProc path
    private var sending = false               // main queue; mirrors what onIORunning last reported
    private var publicDevice: AudioObjectID?
    private var runningBlock: AudioObjectPropertyListenerBlock?
    private var stopWork: DispatchWorkItem?
    /// Main queue. Fired with true when Mac audio starts going to the phone and false when it stops.
    var onIORunning: ((Bool) -> Void)?
    /// How long sending (and the speaker pull) continues after the public device stops running.
    static let idleStopDelay: TimeInterval = 2

    deinit {
        stereoScratch.deallocate()
        monoScratch.deallocate()
    }

    // MARK: - Lookup

    static func addr(_ selector: AudioObjectPropertySelector,
                     scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                     element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func deviceID(uid: String) -> AudioObjectID? {
        var a = addr(kAudioHardwarePropertyTranslateUIDToDevice)
        var cfUID = uid as CFString
        var dev = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let st = withUnsafeMutablePointer(to: &cfUID) { qp -> OSStatus in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a,
                                       UInt32(MemoryLayout<CFString>.size), qp, &size, &dev)
        }
        guard st == noErr, dev != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return dev
    }

    static func internalDeviceID() -> AudioObjectID? { deviceID(uid: internalUID) }

    /// Calls `handler` on the main queue whenever the system device list changes.
    func watchDevices(_ handler: @escaping () -> Void) {
        var a = DeviceIO.addr(kAudioHardwarePropertyDevices)
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        deviceListBlock = block
        _ = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, DispatchQueue.main, block)
    }

    // MARK: - Session IO (main queue)

    /// Call after the public device is shown (conn=1). `ioProc` true = old driver, fallback IOProc path.
    /// Either way the public device's running state decides when Mac audio is being sent.
    func beginSession(ioProc: Bool) {
        ioProcEnabled = ioProc
        sessionActive = true
        attachPublic()
    }

    /// Stops watching and stops the IOProc. Idempotent.
    func endSession() {
        sessionActive = false
        detachPublic()
        stopWork?.cancel()
        stopWork = nil
        speakerGate.open(until: 0)
        stopIO()
        setSending(false)
    }

    /// Call when the system device list changed during a session (the public device may have appeared).
    func devicesChanged() {
        guard sessionActive else { return }
        attachPublic()
    }

    private func attachPublic() {
        guard sessionActive else { return }
        let dev = DeviceIO.deviceID(uid: DeviceIO.publicUID)
        if dev != nil && dev == publicDevice { reevaluate(); return }
        detachPublic()
        guard let d = dev else { reevaluate(); return }
        var a = DeviceIO.addr(kAudioDevicePropertyDeviceIsRunningSomewhere)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.reevaluate() }
        guard AudioObjectAddPropertyListenerBlock(d, &a, DispatchQueue.main, block) == noErr else {
            reevaluate()
            return
        }
        publicDevice = d
        runningBlock = block
        reevaluate()
    }

    private func detachPublic() {
        if let d = publicDevice, let block = runningBlock {
            var a = DeviceIO.addr(kAudioDevicePropertyDeviceIsRunningSomewhere)
            AudioObjectRemovePropertyListenerBlock(d, &a, DispatchQueue.main, block)
        }
        publicDevice = nil
        runningBlock = nil
    }

    private func isPublicRunning() -> Bool {
        guard let d = publicDevice else { return false }
        var a = DeviceIO.addr(kAudioDevicePropertyDeviceIsRunningSomewhere)
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(d, &a, 0, nil, &size, &running) == noErr else { return false }
        return running != 0
    }

    /// Follows the public device's running state. While it runs: sending is on, the speaker pull is open,
    /// and (fallback only) the IOProc runs. When it stops: all of that ends `idleStopDelay` later.
    private func reevaluate() {
        guard sessionActive else { return }
        if isPublicRunning() {
            stopWork?.cancel()
            stopWork = nil
            speakerGate.open(until: .infinity)
            if ioProcEnabled { startIO() } else { setSending(true) }
        } else if stopWork == nil, (ioProcEnabled ? ioProc != nil : sending) {
            speakerGate.open(until: ProcessInfo.processInfo.systemUptime + DeviceIO.idleStopDelay)
            let w = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.stopWork = nil
                if self.ioProcEnabled { self.stopIO() } else { self.setSending(false) }
            }
            stopWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + DeviceIO.idleStopDelay, execute: w)
        }
    }

    /// Reports `sending` changes once (main queue).
    private func setSending(_ on: Bool) {
        guard sending != on else { return }
        sending = on
        onIORunning?(on)
    }

    // MARK: - Driver control

    /// Sets the driver's 'conn' property on the internal device: "1" shows the public device, "0" hides it.
    @discardableResult
    func setConn(_ on: Bool) -> Bool {
        writeCFString(DeviceIO.connSelector, on ? "1" : "0")
    }

    /// Sets the public output latency (frames) via 'ltcy'. The driver applies it to the output stream.
    @discardableResult
    func setDriverLatency(frames: UInt32) -> Bool {
        writeCFString(DeviceIO.ltcySelector, String(frames))
    }

    /// True if some client read the public device's input in the last 500 ms ('mius' = "1").
    func publicInputActive() -> Bool {
        guard let dev = DeviceIO.internalDeviceID() else { return false }
        var a = DeviceIO.addr(DeviceIO.miusSelector)
        var ref: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let st = AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &ref)
        // The driver returns a +1 CFString; takeRetainedValue() hands ownership to us.
        guard st == noErr, let value = ref?.takeRetainedValue() else { return false }
        return (value as String) == "1"
    }

    /// Writes a CFString custom property on the internal device. The driver reads a CFStringRef
    /// (pointer-sized) from the data buffer.
    private func writeCFString(_ selector: AudioObjectPropertySelector, _ s: String) -> Bool {
        guard let dev = DeviceIO.internalDeviceID() else { return false }
        var a = DeviceIO.addr(selector)
        let value = s as CFString
        var ref = Unmanaged.passUnretained(value)
        let st = withExtendedLifetime(value) {
            AudioObjectSetPropertyData(dev, &a, 0, nil, UInt32(MemoryLayout<CFString>.size), &ref)
        }
        return st == noErr
    }

    // MARK: - IOProc (FALLBACK ONLY: used when the driver lacks 'pcmo'/'pcmi', see Session.start)
    //
    // Opening the internal device's input stream here makes macOS show the orange mic dot.
    // Keep this path only for driver/helper version skew; the property path never reaches it.

    /// Starts the IOProc on the internal device. Idempotent. Main thread only (not the audio thread).
    @discardableResult
    private func startIO() -> Bool {
        guard ioProc == nil, let dev = DeviceIO.internalDeviceID() else { return false }
        let sp = speakerRing, mp = micRing
        let ss = stereoScratch, sm = monoScratch
        let sCap = DeviceIO.stereoCap, mCap = DeviceIO.monoCap
        var pid: AudioDeviceIOProcID?
        let st = AudioDeviceCreateIOProcIDWithBlock(&pid, dev, nil) { _, inData, _, outData, _ in
            DeviceIO.cycle(inData, outData, speaker: sp, mic: mp,
                           stereo: ss, stereoCap: sCap, mono: sm, monoCap: mCap)
        }
        guard st == noErr, let proc = pid else { return false }
        guard AudioDeviceStart(dev, proc) == noErr else {
            AudioDeviceDestroyIOProcID(dev, proc)
            return false
        }
        ioDevice = dev
        ioProc = proc
        setSending(true)
        return true
    }

    /// Idempotent. Main thread only.
    private func stopIO() {
        guard let proc = ioProc else { return }
        AudioDeviceStop(ioDevice, proc)
        AudioDeviceDestroyIOProcID(ioDevice, proc)
        ioProc = nil
        setSending(false)
    }

    /// Real-time callback body. No allocation, no locks other than the PCMRing trylock, no logging.
    @inline(__always)
    private static func cycle(_ input: UnsafePointer<AudioBufferList>,
                              _ output: UnsafeMutablePointer<AudioBufferList>,
                              speaker: PCMRing, mic: PCMRing,
                              stereo: UnsafeMutablePointer<Float>, stereoCap: Int,
                              mono: UnsafeMutablePointer<Float>, monoCap: Int) {
        // Input -> speakerRing (stereo interleaved). Handles interleaved (1 buffer) and non-interleaved (2 buffers).
        let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        if inList.count == 1 {
            let b = inList[0]
            if let d = b.mData {
                let n = min(Int(b.mDataByteSize) / 4, stereoCap)
                speaker.write(d.assumingMemoryBound(to: Float.self), count: n, realtime: true)
            }
        } else if inList.count >= 2 {
            let l = inList[0], r = inList[1]
            if let ld = l.mData, let rd = r.mData {
                let frames = min(min(Int(l.mDataByteSize), Int(r.mDataByteSize)) / 4, stereoCap / 2)
                let lp = ld.assumingMemoryBound(to: Float.self)
                let rp = rd.assumingMemoryBound(to: Float.self)
                for i in 0..<frames {
                    stereo[2 * i] = lp[i]
                    stereo[2 * i + 1] = rp[i]
                }
                speaker.write(stereo, count: frames * 2, realtime: true)
            }
        }

        // micRing -> output (mono source, fanned out to every channel of every buffer).
        let outList = UnsafeMutableAudioBufferListPointer(output)
        guard outList.count > 0 else { return }
        let ch0 = max(1, Int(outList[0].mNumberChannels))
        let frames = min(Int(outList[0].mDataByteSize) / (4 * ch0), monoCap)
        mic.read(into: mono, count: frames, realtime: true)
        for i in 0..<outList.count {
            let b = outList[i]
            guard let d = b.mData else { continue }
            let ch = max(1, Int(b.mNumberChannels))
            let fr = min(frames, Int(b.mDataByteSize) / (4 * ch))
            let p = d.assumingMemoryBound(to: Float.self)
            for f in 0..<fr {
                let s = mono[f]
                for c in 0..<ch { p[f * ch + c] = s }
            }
        }
    }
}
