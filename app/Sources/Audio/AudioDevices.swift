import AppKit
import CoreAudio
import Foundation

/// UIDs published by the Mic Enhancer HAL driver (see docs/ARCHITECTURE.md).
enum DriverUID {
    static let mic = "dev.micenhancer.mic"
    static let sink = "dev.micenhancer.sink"
    static let prefix = "dev.micenhancer."
}

struct InputDevice: Identifiable, Hashable, Sendable {
    let uid: String
    let name: String
    /// Identifies the hardware model. Unlike `uid`, which for USB devices includes the port
    /// location, it stays the same when the device is plugged into another port or hub.
    let modelUID: String?
    let transport: UInt32
    var id: String { uid }

    var isBuiltIn: Bool { transport == kAudioDeviceTransportTypeBuiltIn }
    /// Opening its input has side effects beyond this app: a Bluetooth headset drops to its
    /// low-quality call profile, a Continuity microphone takes over the iPhone.
    var isBluetoothOrContinuity: Bool {
        [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE,
         kAudioDeviceTransportTypeContinuityCaptureWired, kAudioDeviceTransportTypeContinuityCaptureWireless]
            .contains(transport)
    }
}

/// Thin, read-mostly wrappers around the CoreAudio HAL object API.
enum AudioDevices {
    private static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func scalar<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                          _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, default value: T) -> T {
        var addr = address(selector, scope)
        var result = value
        var size = UInt32(MemoryLayout<T>.size)
        let status = AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &result)
        return status == noErr ? result : value
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr,
              let value else { return nil }
        return value.takeRetainedValue() as String
    }

    static func allDeviceIDs() -> [AudioObjectID] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    /// Resolves a device UID to an ID; works for hidden devices too.
    static func deviceID(forUID uid: String) -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var cfUID = uid as CFString
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) { ptr in
            AudioObjectGetPropertyData(system, &addr, UInt32(MemoryLayout<CFString>.size), ptr, &size, &id)
        }
        if status == noErr, id != kAudioObjectUnknown { return id }
        return allDeviceIDs().first { string($0, kAudioDevicePropertyDeviceUID) == uid }
    }

    static func channelCount(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func nominalSampleRate(_ device: AudioObjectID) -> Double {
        scalar(device, kAudioDevicePropertyNominalSampleRate, default: Float64(0))
    }

    static func isAlive(_ device: AudioObjectID) -> Bool {
        scalar(device, kAudioDevicePropertyDeviceIsAlive, default: UInt32(0)) != 0
    }

    /// True while any client (in any process) has IO running on the device.
    static func isRunningSomewhere(_ device: AudioObjectID) -> Bool {
        scalar(device, kAudioDevicePropertyDeviceIsRunningSomewhere, default: UInt32(0)) != 0
    }

    /// Usable physical capture devices: alive, with input channels, excluding our own,
    /// virtual and aggregate devices.
    static func physicalInputDevices() -> [InputDevice] {
        allDeviceIDs().compactMap { id in
            guard channelCount(id, scope: kAudioObjectPropertyScopeInput) > 0, isAlive(id),
                  let uid = string(id, kAudioDevicePropertyDeviceUID), !uid.hasPrefix(DriverUID.prefix) else { return nil }
            let transport = scalar(id, kAudioDevicePropertyTransportType, default: UInt32(0))
            guard transport != kAudioDeviceTransportTypeVirtual, transport != kAudioDeviceTransportTypeAggregate else { return nil }
            return InputDevice(uid: uid, name: string(id, kAudioObjectPropertyName) ?? uid,
                               modelUID: string(id, kAudioDevicePropertyModelUID),
                               transport: transport)
        }
    }

    /// Array-valued property (e.g. a list of object IDs).
    static func array<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                          _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                                          of type: T.Type) -> [T] {
        var addr = address(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<T>.stride
        return [T](unsafeUninitializedCapacity: count) { buffer, initialized in
            let ok = AudioObjectGetPropertyData(object, &addr, 0, nil, &size, buffer.baseAddress!) == noErr
            initialized = ok ? Int(size) / MemoryLayout<T>.stride : 0
        }
    }

    static func defaultOutputName() -> String? {
        let id = scalar(system, kAudioHardwarePropertyDefaultOutputDevice, default: AudioObjectID(kAudioObjectUnknown))
        return id == kAudioObjectUnknown ? nil : string(id, kAudioObjectPropertyName)
    }

    /// Names of the apps (other than this one) that currently record from `device`, using the HAL
    /// process objects (macOS 14.2+). Empty when the API is unavailable or nothing matches.
    static func inputClientNames(of device: AudioObjectID) -> [String] {
        guard #available(macOS 14.2, *) else { return [] }
        let me = ProcessInfo.processInfo.processIdentifier
        var names: [String] = []
        for process in array(system, kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self) {
            guard scalar(process, kAudioProcessPropertyIsRunningInput, default: UInt32(0)) != 0 else { continue }
            let pid = scalar(process, kAudioProcessPropertyPID, default: pid_t(-1))
            guard pid > 0, pid != me,
                  array(process, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput, of: AudioObjectID.self)
                    .contains(device) else { continue }
            let name = appName(pid: pid, bundleID: string(process, kAudioProcessPropertyBundleID))
            if let name, !names.contains(name) { names.append(name) }
        }
        return names
    }

    /// Resolves an audio client (often a helper process) to the app the user sees: the process
    /// itself, an ancestor process, or a running app whose bundle ID prefixes the helper's.
    private static func appName(pid: pid_t, bundleID: String?) -> String? {
        var current = pid
        for _ in 0..<8 where current > 1 {
            if let app = NSRunningApplication(processIdentifier: current), app.activationPolicy == .regular {
                return app.localizedName
            }
            current = parentPID(of: current)
        }
        if let bundleID, !bundleID.isEmpty {
            let owner = NSWorkspace.shared.runningApplications
                .filter { app in
                    guard app.activationPolicy == .regular, let id = app.bundleIdentifier else { return false }
                    return bundleID.hasPrefix(id + ".")
                }
                .max { ($0.bundleIdentifier?.count ?? 0) < ($1.bundleIdentifier?.count ?? 0) }
            if let owner { return owner.localizedName }
        }
        return NSRunningApplication(processIdentifier: pid)?.localizedName
    }

    private static func parentPID(of pid: pid_t) -> pid_t {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return 0 }
        return info.kp_eproc.e_ppid
    }

    static func defaultInputUID() -> String? {
        let id = scalar(system, kAudioHardwarePropertyDefaultInputDevice, default: AudioObjectID(kAudioObjectUnknown))
        return id == kAudioObjectUnknown ? nil : string(id, kAudioDevicePropertyDeviceUID)
    }

    /// Changes the system default input. Only called from an explicit user action.
    @discardableResult
    static func setDefaultInput(_ device: AudioObjectID) -> Bool {
        var addr = address(kAudioHardwarePropertyDefaultInputDevice)
        var id = device
        return AudioObjectSetPropertyData(system, &addr, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &id) == noErr
    }

    /// Registers a block for a property change on `object`, delivered on the main queue.
    /// Returns a closure that removes the listener, or nil if registration failed.
    static func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                       _ handler: @escaping @MainActor () -> Void) -> (() -> Void)? {
        var addr = address(selector, kAudioObjectPropertyScopeWildcard)
        let block: AudioObjectPropertyListenerBlock = { _, _ in MainActor.assumeIsolated { handler() } }
        guard AudioObjectAddPropertyListenerBlock(object, &addr, .main, block) == noErr else { return nil }
        return { AudioObjectRemovePropertyListenerBlock(object, &addr, .main, block) }
    }

    static func listenSystem(_ selector: AudioObjectPropertySelector, _ handler: @escaping @MainActor () -> Void) -> (() -> Void)? {
        listen(system, selector, handler)
    }
}
