import AudioToolbox
import CoreAudio
import Foundation

/// Talks to the driver's hidden "Bridge (Internal)" device and to the public "iPhone Speaker & Mic" device.
/// Internal input  (2ch Float32 48k) = Mac system audio going to the phone  -> speakerRing
/// Internal output (1ch Float32 48k) = phone mic going into Mac apps        <- micRing
final class DeviceIO {
    static let internalUID = "com.hasslefree.iphoneaudio.internal"
    static let publicUID = "com.hasslefree.iphoneaudio.public"
    static let connSelector: AudioObjectPropertySelector = 0x636F_6E6E   // 'conn'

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

    // MARK: - Driver control

    /// Sets the driver's 'conn' property on the internal device: "1" shows the public device, "0" hides it.
    @discardableResult
    func setConn(_ on: Bool) -> Bool {
        guard let dev = DeviceIO.internalDeviceID() else { return false }
        var a = DeviceIO.addr(DeviceIO.connSelector)
        // The driver reads a CFStringRef (pointer-sized) from the data buffer.
        let s: String = on ? "1" : "0"
        let value = s as CFString
        var ref = Unmanaged.passUnretained(value)
        let st = withExtendedLifetime(value) {
            AudioObjectSetPropertyData(dev, &a, 0, nil, UInt32(MemoryLayout<CFString>.size), &ref)
        }
        return st == noErr
    }

    // MARK: - IOProc

    /// Starts the IOProc on the internal device. Call from the main thread (not the audio thread).
    @discardableResult
    func startIO() -> Bool {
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
        return true
    }

    func stopIO() {
        guard let proc = ioProc else { return }
        AudioDeviceStop(ioDevice, proc)
        AudioDeviceDestroyIOProcID(ioDevice, proc)
        ioProc = nil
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
