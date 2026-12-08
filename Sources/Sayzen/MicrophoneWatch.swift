import CoreAudio
import Foundation
import IOKit

/// The microphone a recording opened, as far as the person can't see it: which input it is, how it is connected, and
/// the rate it is running at.
struct OpenedMicrophone: Equatable, Sendable {
    enum Transport: Equatable, Sendable { case builtIn, bluetooth, other }
    var uid: String
    var name: String
    var transport: Transport
    var sampleRate: Double
}

extension MicrophoneDevices {
    /// Reads one input's identity, connection and current rate. Core Audio can block, so this runs on `AudioGraphQueue`.
    nonisolated static func describe(_ device: AudioDeviceID) -> OpenedMicrophone? {
        guard let uid = string(device, kAudioDevicePropertyDeviceUID) else { return nil }
        let transport: OpenedMicrophone.Transport
        switch uint32(device, kAudioDevicePropertyTransportType) ?? 0 {
        case kAudioDeviceTransportTypeBuiltIn: transport = .builtIn
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: transport = .bluetooth
        default: transport = .other
        }
        return OpenedMicrophone(uid: uid, name: string(device, kAudioObjectPropertyName) ?? "", transport: transport,
                                sampleRate: float64(device, kAudioDevicePropertyNominalSampleRate) ?? 0)
    }
    private nonisolated static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }
    private nonisolated static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = address(selector), value: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }
    private nonisolated static func float64(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Double? {
        var address = address(selector), value: Float64 = 0, size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr && value.isFinite ? value : nil
    }
    private nonisolated static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector), value: Unmanaged<CFString>?, size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}

/// Whether a MacBook's lid is closed (the power manager's clamshell state). With the lid closed, macOS switches the
/// built-in microphone off, and it records only silence.
enum SystemLid {
    static func isClosed() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        return value as? Bool ?? false
    }
}

/// Microphone problems a recording can't show by itself, each turned into an event the notifications follow
/// (`ToastNotice.recording`):
/// - the input stops delivering audio partway (unplugged, a headset out of range): `microphone-disconnected`, and the
///   recording stops with what was heard before;
/// - a recording with nothing but digital silence: the no-speech event says `silent_input`, or `lid_closed` when the
///   built-in microphone was used with the lid closed;
/// - the built-in microphone opened with the lid closed: `microphone-lid-closed`, at once;
/// - a Bluetooth headset's microphone at call quality: `microphone-bluetooth-quality`, once per headset.
@MainActor final class MicrophoneWatch {
    typealias Sleeper = @MainActor (Duration) async throws -> Void
    /// How long without a single buffer counts as the input gone. A live input delivers one every 10 to 20 ms, silent or not.
    nonisolated static let stallSeconds: TimeInterval = 1.5
    nonisolated static let checkInterval: Duration = .milliseconds(500)
    /// At or below this rate a Bluetooth microphone is in its call profile.
    nonisolated static let callQualityRate: Double = 24_000
    /// Shorter recordings may be silent only because the input was still waking up.
    nonisolated static let silentMinimumSeconds: TimeInterval = 1
    nonisolated static let shownKey = "BluetoothMicrophoneNoticeShown"

    var lidClosed: () -> Bool
    private let sleep: Sleeper
    private let defaults: UserDefaults?
    private var shownBluetooth: [String]
    private var stallWatch: Task<Void, Never>?
    /// The current recording's microphone, once it delivered sound.
    private(set) var microphone: OpenedMicrophone?

    /// `defaults` remembers which headsets were already told about; nil keeps that for this launch only.
    init(lidClosed: @escaping () -> Bool = SystemLid.isClosed, sleep: @escaping Sleeper = { try await Task.sleep(for: $0) }, defaults: UserDefaults? = .standard) {
        self.lidClosed = lidClosed; self.sleep = sleep; self.defaults = defaults
        shownBluetooth = defaults?.stringArray(forKey: Self.shownKey) ?? []
    }

    /// A recording's microphone is known: the notices that apply at once.
    func opened(_ microphone: OpenedMicrophone?) -> [RecordingSessionEvent] {
        self.microphone = microphone
        guard let microphone else { return [] }
        var events: [RecordingSessionEvent] = []
        if microphone.transport == .builtIn, lidClosed() {
            events.append(.init(name: "microphone-lid-closed", payload: ["name": microphone.name]))
        }
        if microphone.transport == .bluetooth, microphone.sampleRate > 0, microphone.sampleRate <= Self.callQualityRate,
           !shownBluetooth.contains(microphone.uid) {
            shownBluetooth = Array((shownBluetooth + [microphone.uid]).suffix(20))
            defaults?.set(shownBluetooth, forKey: Self.shownKey)
            events.append(.init(name: "microphone-bluetooth-quality", payload: ["name": microphone.name, "sample_rate": Int(microphone.sampleRate)]))
        }
        return events
    }

    /// Watches for the input to stop delivering. `gap` is the time since its last buffer, or nil once the recording
    /// is over; `lost` runs once, when the gap grows past `stallSeconds`.
    func watchForStalls(gap: @escaping @MainActor () -> TimeInterval?, lost: @escaping @MainActor () -> Void) {
        stallWatch?.cancel()
        let sleep = self.sleep
        stallWatch = Task { @MainActor in
            while !Task.isCancelled {
                do { try await sleep(Self.checkInterval) } catch { return }
                guard !Task.isCancelled, let gap = gap() else { return }
                if gap > Self.stallSeconds { lost(); return }
            }
        }
    }

    /// Why a recording without speech heard nothing, when it was the microphone: nil for an ordinary quiet one.
    func silenceReason(heardSound: Bool, duration: TimeInterval) -> String? {
        guard !heardSound, duration >= Self.silentMinimumSeconds else { return nil }
        return microphone?.transport == .builtIn && lidClosed() ? "lid_closed" : "silent_input"
    }

    /// The recording is over: stop watching. The microphone stays known until the next recording opens one.
    func recordingEnded() { stallWatch?.cancel(); stallWatch = nil }
    func reset() { recordingEnded(); microphone = nil }
}
