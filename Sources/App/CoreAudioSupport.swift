import CoreAudio
import AudioToolbox
import Foundation

// Small, dependency-free helpers around the AudioObject C API.

extension AudioObjectID {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static let unknownObject = AudioObjectID(kAudioObjectUnknown)
    var isValid: Bool { self != AudioObjectID(kAudioObjectUnknown) }
}

func caAddress(_ selector: AudioObjectPropertySelector,
               _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
               _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
}

enum CA {
    static func has(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var a = address
        return AudioObjectHasProperty(id, &a)
    }

    static func isSettable(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var a = address
        var settable: DarwinBoolean = false
        guard AudioObjectHasProperty(id, &a) else { return false }
        return AudioObjectIsPropertySettable(id, &a, &settable) == noErr && settable.boolValue
    }

    static func get<T>(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, initial: T) -> T? {
        var a = address
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let err = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(id, &a, 0, nil, &size, ptr)
        }
        return err == noErr ? value : nil
    }

    @discardableResult
    static func set<T>(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, _ newValue: T) -> OSStatus {
        var a = address
        var value = newValue
        let size = UInt32(MemoryLayout<T>.size)
        return withUnsafePointer(to: &value) { ptr in
            AudioObjectSetPropertyData(id, &a, 0, nil, size, ptr)
        }
    }

    static func array<T>(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, of: T.Type, zero: T) -> [T] {
        var a = address
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<T>.stride
        var items = [T](repeating: zero, count: count)
        let err = items.withUnsafeMutableBytes { raw in
            AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw.baseAddress!)
        }
        guard err == noErr else { return [] }
        return Array(items.prefix(Int(size) / MemoryLayout<T>.stride))
    }

    static func string(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) -> String? {
        var a = address
        var value: Unmanaged<CFString>? = nil
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let err = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(id, &a, 0, nil, &size, ptr)
        }
        guard err == noErr, let v = value else { return nil }
        return v.takeRetainedValue() as String
    }

    /// Total channel count of a device in a scope (input/output).
    static func channelCount(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var a = caAddress(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func defaultDevice(input: Bool) -> AudioObjectID {
        let sel = input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice
        return get(.system, caAddress(sel), initial: AudioObjectID.unknownObject) ?? .unknownObject
    }

    static func setDefaultDevice(_ id: AudioObjectID, input: Bool) {
        let sel = input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice
        set(.system, caAddress(sel), id)
        if !input {
            // Keep alerts / system sounds on the same device, like Control Center does.
            set(.system, caAddress(kAudioHardwarePropertyDefaultSystemOutputDevice), id)
        }
    }

    static func deviceUID(_ id: AudioObjectID) -> String? {
        string(id, caAddress(kAudioDevicePropertyDeviceUID))
    }
}

/// Owns a property listener block and removes it on deinit.
final class CAListener {
    private let objectID: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let block: AudioObjectPropertyListenerBlock
    private let queue: DispatchQueue
    private var active = false

    init(_ objectID: AudioObjectID, _ address: AudioObjectPropertyAddress, queue: DispatchQueue = .main, _ handler: @escaping () -> Void) {
        self.objectID = objectID
        self.address = address
        self.queue = queue
        self.block = { _, _ in handler() }
        var a = address
        active = AudioObjectAddPropertyListenerBlock(objectID, &a, queue, block) == noErr
    }

    deinit {
        if active { AudioObjectRemovePropertyListenerBlock(objectID, &address, queue, block) }
    }
}
