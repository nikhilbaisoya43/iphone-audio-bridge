// Audio frames on the wire: Opus when the codec is available, otherwise PCM16 with PacketFlags.pcm16 set.
// Both helpers handle one 20 ms frame (IAB.frameSamples per channel).
import Foundation

extension Packet {
    /// One audio packet for a frame of `channels` interleaved channels. Falls back to PCM16 when there is
    /// no encoder or it fails for this frame.
    static func audioFrame(_ samples: UnsafePointer<Float>, channels: Int, encoder: OpusEncoder?,
                           seq: UInt16, ts: UInt32) -> Packet {
        if let data = encoder?.encode(samples) {
            return .audio(seq: seq, ts: ts, payload: data)
        }
        let pcm = PCM16.encode(samples, count: IAB.frameSamples * channels)
        return .audio(seq: seq, ts: ts, payload: pcm, flags: PacketFlags.pcm16)
    }
}

/// Samples of one incoming audio packet, or nil when it cannot be played (no decoder, or a wrong size).
func decodeAudio(_ p: Packet, channels: Int, decoder: OpusDecoder?) -> [Float]? {
    let samples = p.flags & PacketFlags.pcm16 != 0 ? PCM16.decode(p.payload) : decoder?.decode(p.payload)
    guard let s = samples, s.count == IAB.frameSamples * channels else { return nil }
    return s
}
