import AudioToolbox
import CoreAudio
import CoreFoundation
import Foundation
import os

#if !_endian(little)
#error("PropertyAudio copies Float32 bit patterns directly and requires a little-endian host")
#endif

/// Moves audio between the helper and the driver through custom properties (no IOProc, no input stream).
///
/// Driver contract, both on the INTERNAL device, scope global, element main, type CFPropertyList.
/// The property data is a pointer-sized CF object (size MemoryLayout<CFPropertyList>.size):
///   'pcmo' get: returns a +1 CFData of Float32 LE interleaved stereo frames (<= 4096 frames) and drains
///              the driver buffer. Empty CFData (or no data) = nothing buffered.
///   'pcmi' set: CFData of Float32 LE mono samples, appended to what Mac apps record from
///              "iPhone Speaker & Mic".
///
/// Not thread-safe. Call from the session tick queue only (never the audio thread).
final class PropertyAudio {
    static let pcmOutSelector: AudioObjectPropertySelector = 0x70636D6F   // 'pcmo'
    static let pcmInSelector: AudioObjectPropertySelector = 0x70636D69    // 'pcmi'
    static let maxFramesPerRead = 4096
    static let maxReadsPerCall = 4
    static let stereoChannels = 2
    static let monoChannels = 1

    private static let maxReadFloats = maxFramesPerRead * stereoChannels
    private static let log = Logger(subsystem: "com.hasslefree.iphoneaudio.helper", category: "prop")

    private let device: AudioObjectID
    private let scratch: UnsafeMutablePointer<Float>
    /// OSStatus values already logged; each distinct error is logged once.
    private var reported = Set<OSStatus>()

    /// Returns nil if the device is unknown or the driver does not implement both properties
    /// (older driver build): the caller should then fall back to the IOProc path.
    init?(internalDevice: AudioObjectID) {
        guard internalDevice != AudioObjectID(kAudioObjectUnknown) else { return nil }
        for selector in [PropertyAudio.pcmOutSelector, PropertyAudio.pcmInSelector] {
            var a = PropertyAudio.address(selector)
            guard AudioObjectHasProperty(internalDevice, &a) else { return nil }
        }
        device = internalDevice
        scratch = .allocate(capacity: PropertyAudio.maxReadFloats)
        scratch.initialize(repeating: 0, count: PropertyAudio.maxReadFloats)
    }

    deinit { scratch.deallocate() }

    /// Drains available Mac audio (interleaved stereo Float32) into `ring`; returns frames moved.
    /// Reads at most `maxReadsPerCall` times per call. Errors return 0.
    @discardableResult
    func pullSpeaker(into ring: PCMRing) -> Int {
        let scratch = self.scratch
        return PropertyAudio.drain(maxReads: PropertyAudio.maxReadsPerCall, read: { self.readOutput() }) { data in
            let floats = PropertyAudio.decodeFloats(data, channels: PropertyAudio.stereoChannels,
                                                    into: scratch, capacityFloats: PropertyAudio.maxReadFloats)
            guard floats > 0 else { return 0 }
            ring.write(scratch, count: floats)
            return floats / PropertyAudio.stereoChannels
        }
    }

    /// Pushes mono mic samples to the driver. Returns false on error.
    @discardableResult
    func pushMic(_ samples: UnsafePointer<Float>, count: Int) -> Bool {
        guard count > 0 else { return true }
        guard let data = PropertyAudio.makeFloatData(samples, count: count) else { return false }
        var a = PropertyAudio.address(PropertyAudio.pcmInSelector)
        var ref = Unmanaged.passUnretained(data)
        let st = withExtendedLifetime(data) {
            AudioObjectSetPropertyData(device, &a, 0, nil,
                                       UInt32(MemoryLayout<CFPropertyList>.size), &ref)
        }
        if st != noErr { report(st, "set pcmi") }
        return st == noErr
    }

    // MARK: - Driver access

    private func readOutput() -> CFData? {
        var a = PropertyAudio.address(PropertyAudio.pcmOutSelector)
        var ref: Unmanaged<CFData>?
        var size = UInt32(MemoryLayout<CFPropertyList>.size)
        let st = AudioObjectGetPropertyData(device, &a, 0, nil, &size, &ref)
        guard st == noErr else { report(st, "get pcmo"); return nil }
        // The driver returns a +1 CFData; takeRetainedValue() hands ownership to us.
        return ref?.takeRetainedValue()
    }

    private func report(_ st: OSStatus, _ what: String) {
        guard reported.insert(st).inserted else { return }
        PropertyAudio.log.error("\(what, privacy: .public) failed, OSStatus \(st, privacy: .public)")
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    // MARK: - Pure helpers (internal for tests)

    /// Calls `read` until it returns nil or empty data, at most `maxReads` times. `consume` gets each
    /// non-empty CFData and returns the frames it handled. Returns the total frames consumed.
    static func drain(maxReads: Int, read: () -> CFData?, consume: (CFData) -> Int) -> Int {
        var total = 0
        for _ in 0..<maxReads {
            guard let data = read(), CFDataGetLength(data) > 0 else { break }
            total += consume(data)
        }
        return total
    }

    /// Copies Float32 LE samples from `data` into `dst`, whole frames only (`channels` floats per frame),
    /// at most `capacityFloats` floats. Trailing partial bytes are ignored. Returns floats written.
    static func decodeFloats(_ data: CFData, channels: Int, into dst: UnsafeMutablePointer<Float>,
                             capacityFloats: Int) -> Int {
        var n = min(CFDataGetLength(data) / MemoryLayout<Float>.size, capacityFloats)
        n -= n % channels
        guard n > 0, let base = CFDataGetBytePtr(data) else { return 0 }
        UnsafeMutableRawPointer(dst).copyMemory(from: UnsafeRawPointer(base),
                                                byteCount: n * MemoryLayout<Float>.size)
        return n
    }

    /// Wraps `count` Float32 samples (host order, which is little-endian per the #error above) in a CFData.
    static func makeFloatData(_ samples: UnsafePointer<Float>, count: Int) -> CFData? {
        let bytes = UnsafeRawPointer(samples).assumingMemoryBound(to: UInt8.self)
        return CFDataCreate(kCFAllocatorDefault, bytes, CFIndex(count * MemoryLayout<Float>.size))
    }
}

/// Paces mic pushes to the driver at the nominal rate: one 20 ms frame is owed per 20 ms of wall time.
/// Pure (no clock of its own): the caller passes `nowMs` (wrapping UInt32 ms, like `iabNowMs()`).
/// At most `maxFramesPerTick` frames are due per call; the rest of a backlog carries to later ticks.
struct MicPacer {
    static let frameMs = 20.0
    static let maxFramesPerTick = 5

    private var last: UInt32?
    private var owedMs = 0.0

    /// Number of frames to push on this tick. Disabled: resets and returns 0.
    mutating func framesDue(nowMs: UInt32, enabled: Bool) -> Int {
        guard enabled else {
            last = nil
            owedMs = 0
            return 0
        }
        guard let prev = last else {
            last = nowMs          // first tick only sets the baseline
            return 0
        }
        last = nowMs
        owedMs += Double(nowMs &- prev)
        let n = min(Int(owedMs / MicPacer.frameMs), MicPacer.maxFramesPerTick)
        owedMs -= Double(n) * MicPacer.frameMs
        return n
    }
}
