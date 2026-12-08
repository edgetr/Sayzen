import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

enum MicrophoneDeviceError: LocalizedError {
    case unavailable, noSystemInput
    var errorDescription: String? {
        switch self {
        case .unavailable: return "The selected microphone is unavailable. Reconnect it or choose another input in Settings."
        case .noSystemInput: return "This Mac has no input selected. Choose one in System Settings › Sound › Input, or pick a microphone in Settings."
        }
    }
}

/// Which microphone a recording uses. `system` follows macOS's input (System Settings › Sound › Input) and is read
/// again for every recording, so a change there applies to the next one. `device` is a microphone the person picked.
enum MicrophoneSelection: Equatable, Sendable {
    case system
    case device(uid: String)

    static func from(settings: [String: Any]) -> MicrophoneSelection {
        guard settings["microphone_mode"] as? String == "static",
              let uid = settings["preferred_microphone_reference"] as? String, !uid.isEmpty else { return .system }
        return .device(uid: uid)
    }

    /// Settings saved before the system mode. The old default, "auto" (Sayzen's own pick of a microphone), becomes the
    /// system input; a microphone the person picked stays. The Bluetooth switch only steered that pick, so it goes.
    static func migrate(_ settings: inout [String: Any]) {
        if from(settings: settings) == .system {
            settings["microphone_mode"] = "system"
            settings["preferred_microphone_reference"] = NSNull(); settings["preferred_microphone_name"] = NSNull()
        }
        settings.removeValue(forKey: "auto_detect_include_bluetooth")
    }

    /// The device to open now. Nothing is enumerated on the way to the microphone: one read of the system input, or one
    /// lookup of the picked microphone's UID. A picked microphone that is gone is reported, never silently replaced.
    func resolve(systemInput: () -> AudioDeviceID?, deviceForUID: (String) -> AudioDeviceID?) throws -> AudioDeviceID {
        switch self {
        case .system:
            guard let device = systemInput() else { throw MicrophoneDeviceError.noSystemInput }
            return device
        case .device(let uid):
            guard let device = deviceForUID(uid) else { throw MicrophoneDeviceError.unavailable }
            return device
        }
    }

    func resolve() throws -> AudioDeviceID {
        try resolve(systemInput: MicrophoneDevices.systemInputID, deviceForUID: MicrophoneDevices.inputID(uid:))
    }
}

/// Read-only Core Audio inventory; enumeration does not open or record input.
enum MicrophoneDevices {
    /// Barge-in is safe only when a headset microphone and its matching output isolate Sayzen's speech.
    static func canInterruptSpeech(selection: MicrophoneSelection) -> Bool {
        guard let input = try? selection.resolve(), isBluetooth(input),
              let name = stringProperty(input, kAudioObjectPropertyName)?.lowercased(),
              ["airpods", "headset", "headphone", "earbud", "beats"].contains(where: name.contains),
              let output = uint32Property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice), isBluetooth(output)
        else { return false }
        return input == output || stringProperty(output, kAudioObjectPropertyName)?.lowercased() == name
    }
    /// Every input, the system input first. The system input is always listed, even when it is virtual and
    /// virtual microphones are hidden, so the page can name what "System default" means.
    static func list(includeVirtual: Bool = true) -> [[String: Any]] {
        let defaultID = systemInputID()
        return inputIDs().compactMap { device -> (AudioDeviceID, [String: Any])? in
            guard let uid = stringProperty(device, kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(device, kAudioObjectPropertyName) else { return nil }
            let transport = uint32Property(device, kAudioDevicePropertyTransportType) ?? 0
            let virtual = transport == kAudioDeviceTransportTypeVirtual || transport == kAudioDeviceTransportTypeAggregate
            guard includeVirtual || !virtual || device == defaultID else { return nil }
            return (device, [
                "id": uid,
                "name": name,
                "is_default": device == defaultID,
                "is_bluetooth": transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE,
                "is_virtual": virtual
            ])
        }.sorted { left, right in
            if left.0 == defaultID { return right.0 != defaultID }
            if right.0 == defaultID { return false }
            return (left.1["name"] as? String ?? "").localizedCaseInsensitiveCompare(right.1["name"] as? String ?? "") == .orderedAscending
        }.map(\.1)
    }

    /// The name of macOS's input, or nil when the Mac has none.
    static func systemInputName() -> String? {
        systemInputID().flatMap { stringProperty($0, kAudioObjectPropertyName) }
    }

    static func isBluetooth(_ device: AudioDeviceID) -> Bool {
        let transport = uint32Property(device, kAudioDevicePropertyTransportType) ?? 0
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    /// macOS's input device (System Settings › Sound › Input).
    static func systemInputID() -> AudioDeviceID? {
        let value = uint32Property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice)
        return value == 0 || value == kAudioObjectUnknown ? nil : value
    }

    /// The connected input with this UID, found by one Core Audio lookup rather than by listing every device.
    static func inputID(uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                                  mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var qualifier: CFString = uid as CFString
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafeMutablePointer(to: &qualifier) { pointer in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                       UInt32(MemoryLayout<CFString>.size), pointer, &size, &device)
        }
        guard status == noErr, device != kAudioObjectUnknown, inputChannelCount(device) > 0 else { return nil }
        return device
    }

    private static func inputIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        let result = devices.withUnsafeMutableBytes { bytes in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, bytes.baseAddress!)
        }
        guard result == noErr else { return [] }
        return devices.filter { inputChannelCount($0) > 0 }
    }

    private static func inputChannelCount(_ device: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
              size >= MemoryLayout<AudioBufferList>.size else { return 0 }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, storage) == noErr else { return 0 }
        let buffers = UnsafeMutableAudioBufferListPointer(storage.assumingMemoryBound(to: AudioBufferList.self))
        return buffers.reduce(0) { $0 + $1.mNumberChannels }
    }

    private static func uint32Property(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func stringProperty(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr,
              let value else { return nil }
        return value.takeRetainedValue() as String
    }
}

/// Tells when macOS's input changes (System Settings › Sound › Input) or a microphone is connected or removed, so
/// Settings can show it. Recordings don't depend on it: each one reads the system input as it starts.
/// Several Core Audio notices for one change (a headset arriving changes both) become one call.
@MainActor final class MicrophoneChangeObserver {
    /// Starts listening for one Core Audio property on the main queue; returns how to stop.
    typealias Subscribe = (AudioObjectPropertySelector, @escaping @Sendable () -> Void) -> (() -> Void)
    private var stops: [() -> Void] = []
    private var pending = false
    private let onChange: @MainActor () -> Void

    init(subscribe: Subscribe = MicrophoneChangeObserver.coreAudio, onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices] {
            stops.append(subscribe(selector) { [weak self] in Task { @MainActor in self?.changed() } })
        }
    }

    private func changed() {
        guard !pending, !stops.isEmpty else { return }
        pending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pending = false
            if !self.stops.isEmpty { self.onChange() }
        }
    }

    func invalidate() { stops.forEach { $0() }; stops.removeAll() }

    nonisolated static func coreAudio(_ selector: AudioObjectPropertySelector, _ handler: @escaping @Sendable () -> Void) -> (() -> Void) {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        guard AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block) == noErr else { return {} }
        return {
            var address = address
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block)
        }
    }
}
