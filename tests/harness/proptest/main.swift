import CoreFoundation
import Foundation

var failures = 0
func check(_ cond: Bool, _ name: String) {
    print(cond ? "PASS" : "FAIL", name)
    if !cond { failures += 1 }
}

// Float32 LE bytes for a value (host is little-endian; checked by PropertyAudio's #error).
func bytes(_ f: [Float]) -> [UInt8] { f.flatMap { withUnsafeBytes(of: $0.bitPattern.littleEndian) { Array($0) } } }

// 1. Stereo round trip: floats -> CFData (as the driver would return) -> decode.
let stereo: [Float] = [0.25, -0.5, 1.0, -1.0, 0.125, 0.0, -0.75, 0.5]   // 4 frames
let stereoData = stereo.withUnsafeBufferPointer { PropertyAudio.makeFloatData($0.baseAddress!, count: $0.count)! }
var out = [Float](repeating: 9, count: 16)
let n1 = out.withUnsafeMutableBufferPointer {
    PropertyAudio.decodeFloats(stereoData, channels: 2, into: $0.baseAddress!, capacityFloats: 16)
}
check(n1 == 8 && Array(out[0..<8]) == stereo, "stereo round trip (\(n1) floats)")

// 2. Mono round trip with Float32 LE bytes checked explicitly.
let mono: [Float] = [0.1, -0.2, 0.3]
let monoData = mono.withUnsafeBufferPointer { PropertyAudio.makeFloatData($0.baseAddress!, count: $0.count)! }
let monoBytes = Array(UnsafeBufferPointer(start: CFDataGetBytePtr(monoData), count: CFDataGetLength(monoData)))
check(CFDataGetLength(monoData) == 12 && monoBytes == bytes(mono), "mono CFData is 12 bytes, Float32 LE")
var monoOut = [Float](repeating: 9, count: 8)
let n2 = monoOut.withUnsafeMutableBufferPointer {
    PropertyAudio.decodeFloats(monoData, channels: 1, into: $0.baseAddress!, capacityFloats: 8)
}
check(n2 == 3 && Array(monoOut[0..<3]) == mono, "mono round trip")

// 3. Empty data -> 0 floats; nil data handled by drain.
let emptyData = CFDataCreate(nil, nil, 0)!
let n3 = out.withUnsafeMutableBufferPointer {
    PropertyAudio.decodeFloats(emptyData, channels: 2, into: $0.baseAddress!, capacityFloats: 16)
}
check(n3 == 0, "empty CFData decodes to 0 floats")

// 4. Odd byte counts: 10 bytes stereo = 2 floats (one whole frame) + 2 stray bytes -> 2 floats.
let odd10 = bytes([0.5, 0.5]).prefix(10)                       // 2 floats + 2 stray bytes
let odd10Data = Data(odd10) as CFData
let n4a = out.withUnsafeMutableBufferPointer {
    PropertyAudio.decodeFloats(odd10Data, channels: 2, into: $0.baseAddress!, capacityFloats: 16)
}
check(n4a == 2, "10 bytes stereo: 2 floats, 2 stray bytes ignored (\(n4a))")
let six: [Float] = [1, 2, 3, 4, 5, 6]
let sixData = Data(bytes(six) + [0xAB, 0xCD]) as CFData   // 26 bytes
let n4b = out.withUnsafeMutableBufferPointer {
    PropertyAudio.decodeFloats(sixData, channels: 2, into: $0.baseAddress!, capacityFloats: 16)
}
check(n4b == 6 && Array(out[0..<6]) == six, "26 bytes stereo: 6 floats, 2 stray bytes ignored (\(n4b))")
let n4c = out.withUnsafeMutableBufferPointer {
    PropertyAudio.decodeFloats(sixData, channels: 1, into: $0.baseAddress!, capacityFloats: 16)
}
check(n4c == 6, "26 bytes mono: 6 floats (\(n4c))")

// 5. Capacity clamp: 8 stereo floats available, capacity 4 -> 4 floats.
let n5 = out.withUnsafeMutableBufferPointer {
    PropertyAudio.decodeFloats(stereoData, channels: 2, into: $0.baseAddress!, capacityFloats: 4)
}
check(n5 == 4, "capacity clamp to 4 floats (\(n5))")

// 6. 4-read cap: driver always has data -> exactly 4 reads.
var reads = 0
let total6 = PropertyAudio.drain(maxReads: PropertyAudio.maxReadsPerCall, read: { reads += 1; return stereoData }) { d in
    CFDataGetLength(d) / 8
}
check(reads == 4 && total6 == 16, "4-read cap: reads=\(reads) frames=\(total6)")

// 7. Empty CFData stops the loop early (drained).
var script: [CFData?] = [stereoData, emptyData, stereoData]
var reads7 = 0
let total7 = PropertyAudio.drain(maxReads: 4, read: { reads7 += 1; return script.removeFirst() }) { _ in 4 }
check(reads7 == 2 && total7 == 4, "empty CFData stops drain: reads=\(reads7) frames=\(total7)")

// 8. nil read (driver error) stops the loop at once.
var reads8 = 0
let total8 = PropertyAudio.drain(maxReads: 4, read: { reads8 += 1; return nil }) { _ in 99 }
check(reads8 == 1 && total8 == 0, "nil read returns 0 frames, no consume")

// 9. Non-empty but sub-frame data is consumed as 0 frames and the loop keeps reading.
var reads9 = 0
let tiny = Data([1, 2, 3]) as CFData
let total9 = PropertyAudio.drain(maxReads: 4, read: { reads9 += 1; return tiny }) { d in
    PropertyAudio.decodeFloats(d, channels: 2, into: UnsafeMutablePointer<Float>.allocate(capacity: 8), capacityFloats: 8) / 2
}
check(reads9 == 4 && total9 == 0, "sub-frame chunks: 4 reads, 0 frames (\(reads9))")

print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
