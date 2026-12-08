import AVFoundation
import CoreAudio
import XCTest
@testable import Sayzen

/// Which microphone a recording opens, the move from the old automatic pick, and capture from the first buffer on.
final class MicrophoneSelectionTests: XCTestCase {
    func testSelectionFollowsTheSystemInputUnlessAMicrophoneWasPickedAndTheOldAutomaticPickMoves() {
        for settings: [String: Any] in [[:], ["microphone_mode": "auto", "preferred_microphone_reference": "Headset"],
                                        ["microphone_mode": "static", "preferred_microphone_reference": ""]] {
            XCTAssertEqual(MicrophoneSelection.from(settings: settings), .system)
        }
        XCTAssertEqual(MicrophoneSelection.from(settings: ["microphone_mode": "static", "preferred_microphone_reference": "Headset"]), .device(uid: "Headset"))
        var automatic: [String: Any] = ["microphone_mode": "auto", "preferred_microphone_reference": NSNull(), "auto_detect_include_bluetooth": true, "show_virtual_microphones": false]
        MicrophoneSelection.migrate(&automatic)
        XCTAssertEqual(automatic["microphone_mode"] as? String, "system")
        XCTAssertNil(automatic["auto_detect_include_bluetooth"])
        XCTAssertEqual(automatic["show_virtual_microphones"] as? Bool, false)
        var picked: [String: Any] = ["microphone_mode": "static", "preferred_microphone_reference": "Studio-UID"]
        MicrophoneSelection.migrate(&picked); MicrophoneSelection.migrate(&picked)
        XCTAssertEqual(picked["preferred_microphone_reference"] as? String, "Studio-UID")
    }

    /// The system input is read when each recording opens, with no listing of devices; a picked one is never replaced.
    func testEachRecordingResolvesItsMicrophoneAfresh() throws {
        var systemInput: AudioDeviceID? = 148
        var lookups = 0
        let lookup: (String) -> AudioDeviceID? = { _ in lookups += 1; return 7 }
        XCTAssertEqual(try MicrophoneSelection.system.resolve(systemInput: { systemInput }, deviceForUID: lookup), 148)
        systemInput = 135
        XCTAssertEqual(try MicrophoneSelection.system.resolve(systemInput: { systemInput }, deviceForUID: lookup), 135)
        XCTAssertEqual(lookups, 0)
        systemInput = nil
        XCTAssertThrowsError(try MicrophoneSelection.system.resolve(systemInput: { systemInput }, deviceForUID: lookup))
        let devices: [String: AudioDeviceID] = ["Headset": 148, "BuiltIn": 135]
        XCTAssertEqual(try MicrophoneSelection.device(uid: "BuiltIn").resolve(systemInput: { 148 }, deviceForUID: { devices[$0] }), 135)
        XCTAssertThrowsError(try MicrophoneSelection.device(uid: "Gone").resolve(systemInput: { 148 }, deviceForUID: { devices[$0] })) {
            guard case MicrophoneDeviceError.unavailable = $0 else { return XCTFail("Expected unavailable, got \($0)") }
        }
    }

    @MainActor func testSystemInputAndDeviceChangesReachSettingsOnceUntilInvalidated() async {
        let hal = FakeHAL()
        var changes = 0
        let observer = MicrophoneChangeObserver(subscribe: hal.subscribe) { changes += 1 }
        XCTAssertEqual(Set(hal.handlers.keys), [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices])
        // A headset arriving changes the device list and the system input together: one refresh.
        hal.fire(kAudioHardwarePropertyDevices); hal.fire(kAudioHardwarePropertyDefaultInputDevice)
        for _ in 0..<200 where changes < 1 { try? await Task.sleep(for: .milliseconds(5)) }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(changes, 1)
        observer.invalidate()
        XCTAssertEqual(hal.stopped, 2)
        hal.fire(kAudioHardwarePropertyDefaultInputDevice)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(changes, 1)
    }

    /// Buffers that arrive while the input is still starting (before `start` returns) are written too; an input that
    /// cannot start is closed again.
    func testEveryBufferFromTheFirstDeliveredIsRecordedAndAFailedStartIsClosed() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-microphone-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let input = GeneratedInput(format: format)
        input.duringStart = [try Self.buffer(format, frames: 4_800, value: 0), try Self.buffer(format, frames: 4_800, value: 0.3)]
        let events = EventLog()
        let started = try AudioCapture.startInput(
            selection: .system, open: { _ in input }, file: directory.appendingPathComponent("first.wav"),
            callbacks: .init(onFrame: { _ in }, onLimit: {}, onFirstPCM: { events.append("sound") }, onFailure: { events.append("failure") }),
            inputCallback: CaptureInputCallbackSignal { events.append("buffer") })
        for _ in 0..<3 { input.deliver(try Self.buffer(format, frames: 4_800, value: 0.3)) }
        XCTAssertEqual(try started.sink.finish(), 0.5, accuracy: 0.002, "Five 100 ms buffers, the first two delivered while starting")
        XCTAssertEqual(events.values, ["buffer", "sound"])
        started.input.stop()
        XCTAssertTrue(input.stopped)

        let broken = GeneratedInput(format: format); broken.failsToStart = true
        XCTAssertThrowsError(try AudioCapture.startInput(selection: .device(uid: "Headset"), open: { _ in broken }, file: directory.appendingPathComponent("x.wav"),
            callbacks: .init(onFrame: { _ in }, onLimit: {}, onFirstPCM: {}, onFailure: {}), inputCallback: CaptureInputCallbackSignal {}))
        XCTAssertTrue(broken.stopped)

        // A headset that settles on another rate mid-recording: the recording goes on at 16 kHz without losing what came before.
        let wide = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let narrow = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let sink = try PCMRecordingSink(sourceFormat: wide, fileURL: directory.appendingPathComponent("change.wav"), onFrame: { _ in }, onLimit: {})
        for _ in 0..<5 { sink.append(try Self.buffer(wide, frames: 4_800, value: 0.2)) }
        for _ in 0..<5 { sink.append(try Self.buffer(narrow, frames: 2_400, value: 0.2)) }
        XCTAssertEqual(try sink.finish(), 1.0, accuracy: 0.01)
    }

    private static func buffer(_ format: AVAudioFormat, frames: AVAudioFrameCount, value: Float) throws -> AVAudioPCMBuffer {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        for channel in 0..<Int(format.channelCount) { buffer.floatChannelData![channel].initialize(repeating: value, count: Int(frames)) }
        return buffer
    }
}

/// A microphone made of generated buffers. `duringStart` arrives before `start` returns, as a real device's first callback can.
private final class GeneratedInput: CaptureInput, @unchecked Sendable {
    let format: AVAudioFormat
    var duringStart: [AVAudioPCMBuffer] = []
    var failsToStart = false
    private(set) var stopped = false
    private var receive: (@Sendable (AVAudioPCMBuffer) -> Void)?
    init(format: AVAudioFormat) { self.format = format }
    func start(_ receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        if failsToStart { throw CaptureError.cannotRecord }
        self.receive = receive
        duringStart.forEach(receive)
    }
    func deliver(_ buffer: AVAudioPCMBuffer) { receive?(buffer) }
    func stop() { stopped = true; receive = nil }
}

@MainActor private final class FakeHAL {
    var handlers: [AudioObjectPropertySelector: @Sendable () -> Void] = [:]
    var stopped = 0
    lazy var subscribe: MicrophoneChangeObserver.Subscribe = { [unowned self] selector, handler in
        self.handlers[selector] = handler
        return { [unowned self] in self.stopped += 1; self.handlers[selector] = nil }
    }
    func fire(_ selector: AudioObjectPropertySelector) { handlers[selector]?() }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock(); private var items: [String] = []
    func append(_ item: String) { lock.lock(); items.append(item); lock.unlock() }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return items }
}
