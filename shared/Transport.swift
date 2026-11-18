import Foundation

/// A bidirectional packet pipe (Wi-Fi peer or USB stream), implemented per platform.
/// Callbacks may fire on any thread; set them before the transport starts delivering.
protocol Transport: AnyObject {
    var kind: String { get }              // "USB" or "Wi-Fi"
    var onPacket: ((Packet) -> Void)? { get set }
    var onClose: (() -> Void)? { get set }
    func send(_ p: Packet)                // thread-safe, non-blocking
    func close()
}
