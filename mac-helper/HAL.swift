import CoreAudio
import Foundation

/// Typed wrappers over AudioObjectGet/Set/Add/RemovePropertyData: one line per property access.
enum HAL {
    static func address(_ selector: AudioObjectPropertySelector,
                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func has(_ object: AudioObjectID, _ a: AudioObjectPropertyAddress) -> Bool {
        var a = a
        return AudioObjectHasProperty(object, &a)
    }

    /// A plain value (UInt32, Float32, ...). nil on error.
    static func value<T>(_ object: AudioObjectID, _ a: AudioObjectPropertyAddress, initial: T) -> T? {
        var a = a, v = initial
        var size = UInt32(MemoryLayout<T>.size)
        let st = withUnsafeMutableBytes(of: &v) { AudioObjectGetPropertyData(object, &a, 0, nil, &size, $0.baseAddress!) }
        return st == noErr ? v : nil
    }

    /// Writes a plain value (UInt32, Float32, AudioObjectID, ...). Returns the status.
    @discardableResult
    static func set<T>(_ object: AudioObjectID, _ a: AudioObjectPropertyAddress, value: T) -> OSStatus {
        var a = a, v = value
        return withUnsafeBytes(of: &v) { raw in
            AudioObjectSetPropertyData(object, &a, 0, nil, UInt32(MemoryLayout<T>.size), raw.baseAddress!)
        }
    }

    /// True when the property exists and its value can be written.
    static func isSettable(_ object: AudioObjectID, _ a: AudioObjectPropertyAddress) -> Bool {
        var a = a
        var settable: DarwinBoolean = false
        return AudioObjectHasProperty(object, &a) && AudioObjectIsPropertySettable(object, &a, &settable) == noErr && settable.boolValue
    }

    /// A +1 CF object from the driver (CFString or CFData); the caller takes ownership. Status is kept for logging.
    static func retained<T: AnyObject>(_ object: AudioObjectID, _ a: AudioObjectPropertyAddress) -> (status: OSStatus, value: T?) {
        var a = a, ref: Unmanaged<T>?
        var size = UInt32(MemoryLayout<Unmanaged<T>?>.size)
        let st = AudioObjectGetPropertyData(object, &a, 0, nil, &size, &ref)
        return (st, ref?.takeRetainedValue())
    }

    /// Writes a CF object as a pointer-sized value; the driver reads the CF reference from the data.
    @discardableResult
    static func setObject<T: AnyObject>(_ object: AudioObjectID, _ a: AudioObjectPropertyAddress, _ value: T) -> OSStatus {
        var a = a, ref = Unmanaged.passUnretained(value)
        return withExtendedLifetime(value) {
            AudioObjectSetPropertyData(object, &a, 0, nil, UInt32(MemoryLayout<UnsafeRawPointer>.size), &ref)
        }
    }

    /// Listener on the main queue; removal needs the same block.
    @discardableResult
    static func listen(_ object: AudioObjectID, _ a: AudioObjectPropertyAddress,
                       _ block: @escaping AudioObjectPropertyListenerBlock) -> OSStatus {
        var a = a
        return AudioObjectAddPropertyListenerBlock(object, &a, DispatchQueue.main, block)
    }

    static func unlisten(_ object: AudioObjectID, _ a: AudioObjectPropertyAddress,
                         _ block: @escaping AudioObjectPropertyListenerBlock) {
        var a = a
        AudioObjectRemovePropertyListenerBlock(object, &a, DispatchQueue.main, block)
    }
}
