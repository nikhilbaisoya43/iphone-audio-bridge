// Cover art for the now-playing feature. Pure logic (no ImageIO, no UIKit): the Mac splits a JPEG into
// chunks, the phone reassembles them. Both sides use it, and the scratchpad harness compiles it directly.
import Foundation

public enum Artwork {
    /// Partial transfers older than this are dropped, and the phone asks for the cover again once.
    public static let timeout: Double = 5

    /// FNV-1a of the JPEG bytes. Never 0, because 0 means "no artwork".
    public static func id(for jpeg: Data) -> UInt32 {
        var h: UInt32 = 2_166_136_261
        for b in jpeg {
            h ^= UInt32(b)
            h = h &* 16_777_619
        }
        return h == 0 ? 1 : h
    }

    /// Splits a JPEG into chunks of at most `NowPlayingWire.maxArtworkChunk` bytes. Empty for empty input
    /// or for more chunks than the u16 count can carry.
    public static func chunks(id: UInt32, jpeg: Data) -> [ArtworkChunk] {
        let size = NowPlayingWire.maxArtworkChunk
        let n = (jpeg.count + size - 1) / size
        guard n > 0, n <= Int(UInt16.max) else { return [] }
        let base = jpeg.startIndex
        return (0..<n).map { i in
            let lo = base + i * size
            let hi = min(lo + size, jpeg.endIndex)
            return ArtworkChunk(id: id, index: UInt16(i), count: UInt16(n), bytes: Data(jpeg[lo..<hi]))
        }
    }
}

/// Phone side. Feed it the now-playing info (`expect`), each chunk (`accept`) and a periodic `tick`.
/// It returns what to show or ask for. Not thread-safe: the session queue owns it.
public final class ArtworkReceiver {
    public enum Action: Equatable {
        case none
        case request(UInt32)      // the cover did not arrive in time: ask the Mac once
        case show(UInt32, Data)   // a complete JPEG for the current track
        case hide                 // the current track has no cover
    }

    /// The artworkID on screen (0 = none).
    public private(set) var shownID: UInt32 = 0
    private var wantedID: UInt32 = 0
    private var wantedSince: Double = 0
    private var requested = false
    private var givenUpID: UInt32 = 0     // a cover we asked for twice and never got: not asked for again
    private var last: (id: UInt32, jpeg: Data)?
    private var partial: (id: UInt32, parts: [Data?], started: Double)?

    public init() {}

    public func reset() {
        shownID = 0
        wantedID = 0
        requested = false
        givenUpID = 0
        last = nil
        partial = nil
    }

    /// A nowPlaying packet carries `id`. Its cover is shown now if it is already complete, else awaited.
    public func expect(_ id: UInt32, now: Double) -> Action {
        if id == 0 {
            wantedID = 0
            requested = false
            return hideIfShown()
        }
        if id == shownID {
            return .none
        }
        if let l = last, l.id == id {
            wantedID = 0
            shownID = id
            return .show(id, l.jpeg)
        }
        if wantedID != id && id != givenUpID {
            givenUpID = 0
            wantedID = id
            wantedSince = now
            requested = false
        }
        return hideIfShown()
    }

    /// One artworkChunk. Returns `.show` when this chunk completes the cover the phone is waiting for.
    public func accept(_ c: ArtworkChunk, now: Double) -> Action {
        guard c.count > 0, c.index < c.count, !c.bytes.isEmpty else { return .none }
        let count = Int(c.count)
        if partial == nil || partial!.id != c.id || partial!.parts.count != count {
            partial = (c.id, Array(repeating: nil, count: count), now)
        }
        partial!.parts[Int(c.index)] = c.bytes
        guard partial!.parts.allSatisfy({ $0 != nil }) else { return .none }
        let jpeg = partial!.parts.reduce(into: Data()) { $0.append($1!) }
        partial = nil
        last = (c.id, jpeg)
        guard c.id == wantedID else { return .none }
        wantedID = 0
        requested = false
        shownID = c.id
        return .show(c.id, jpeg)
    }

    /// Call periodically (the session tick). Drops an incomplete transfer after `Artwork.timeout` and
    /// requests a missing cover once. A second timeout gives up until the Mac names the cover again.
    public func tick(now: Double) -> Action {
        if let p = partial, now - p.started >= Artwork.timeout {
            partial = nil
        }
        guard wantedID != 0, now - wantedSince >= Artwork.timeout else { return .none }
        if !requested {
            requested = true
            wantedSince = now
            return .request(wantedID)
        }
        givenUpID = wantedID
        wantedID = 0
        requested = false
        return .none
    }

    private func hideIfShown() -> Action {
        guard shownID != 0 else { return .none }
        shownID = 0
        return .hide
    }
}
