import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import os

/// A started microphone: hands over each buffer it captures until it is stopped. Recording and the Settings level
/// meter use the same kind of input; tests give them a generated one.
protocol CaptureInput: AnyObject, Sendable {
    /// The format of the buffers it delivers.
    var format: AVAudioFormat { get }
    /// Starts delivery. `receive` runs on Core Audio's input thread with a buffer that is only valid during the call.
    func start(_ receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws
    /// Stops delivery and closes the device. Returns after the last `receive` has finished.
    func stop()
}

/// Opens an input for a selection. Runs on `AudioGraphQueue`.
typealias CaptureInputOpener = @Sendable (MicrophoneSelection) throws -> CaptureInput

/// One input-only Core Audio unit (AUHAL with its output side switched off) on one device.
///
/// Recording used to go through `AVAudioEngine`, whose input node is one half of a full-duplex unit. When the input
/// and output are different devices (a Bluetooth headset is two: its microphone and its speakers), the engine first
/// builds a private aggregate of both, and with a Bluetooth device in it that took about three seconds on every
/// recording, before any audio could arrive. Pointing it at another microphone took three more and then delivered
/// nothing. This unit never touches the output: it opens just the microphone, so the time to the first buffer is
/// what the device itself needs (about 50 ms for a built-in microphone).
final class MicrophoneInputUnit: CaptureInput, @unchecked Sendable {
    static let open: CaptureInputOpener = { selection in try MicrophoneInputUnit(device: selection.resolve()) }
    private static let log = Logger(subsystem: "com.sayzen.mac", category: "microphone")
    /// Upper bound on the frames Core Audio asks for in one callback; the render buffer is allocated once at this size.
    private static let maximumFrames: UInt32 = 8_192

    let device: AudioDeviceID
    /// Read on the input thread, replaced only while the unit is stopped (see `formatChanged`).
    private(set) var format: AVAudioFormat
    private var buffer: AVAudioPCMBuffer
    private let unit: AudioUnit
    private var receive: (@Sendable (AVAudioPCMBuffer) -> Void)?
    private let lock = NSLock()
    private var running = false
    private var disposed = false

    init(device: AudioDeviceID) throws {
        self.device = device
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                                    componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var instance: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &description),
              AudioComponentInstanceNew(component, &instance) == noErr, let instance else { throw CaptureError.cannotRecord }
        unit = instance
        do {
            var on: UInt32 = 1, off: UInt32 = 0, device = device, frames = Self.maximumFrames
            try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, UInt32(MemoryLayout<UInt32>.size)))
            try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, UInt32(MemoryLayout<UInt32>.size)))
            try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, UInt32(MemoryLayout<AudioDeviceID>.size)))
            try Self.check(AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &frames, UInt32(MemoryLayout<UInt32>.size)))
            (format, buffer) = try Self.configure(unit)
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error is MicrophoneDeviceError ? error : CaptureError.cannotRecord
        }
    }

    deinit { close() }

    func start(_ receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        self.receive = receive
        let context = Unmanaged.passUnretained(self).toOpaque()
        var callback = AURenderCallbackStruct(inputProc: Self.inputProc, inputProcRefCon: context)
        do {
            try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                                &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)))
            // A device that changes its rate (a headset settling on a codec) must not leave the buffers mislabelled.
            try Self.check(AudioUnitAddPropertyListener(unit, kAudioUnitProperty_StreamFormat, Self.formatListener, context))
            try Self.check(AudioUnitInitialize(unit))
            try Self.check(AudioOutputUnitStart(unit))
        } catch {
            close()
            throw CaptureError.cannotRecord
        }
        lock.lock(); running = true; lock.unlock()
    }

    func stop() { close() }

    private func close() {
        lock.lock()
        guard !disposed else { lock.unlock(); return }
        disposed = true; running = false
        lock.unlock()
        // Stopping waits for a callback in progress, so nothing renders into a released buffer.
        AudioOutputUnitStop(unit)
        AudioUnitRemovePropertyListenerWithUserData(unit, kAudioUnitProperty_StreamFormat, Self.formatListener, Unmanaged.passUnretained(self).toOpaque())
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    private static let inputProc: AURenderCallback = { context, flags, time, bus, frames, _ in
        Unmanaged<MicrophoneInputUnit>.fromOpaque(context).takeUnretainedValue().render(flags: flags, time: time, bus: bus, frames: frames)
    }
    private static let formatListener: AudioUnitPropertyListenerProc = { context, _, _, scope, element in
        guard scope == kAudioUnitScope_Input, element == 1 else { return }
        let input = Unmanaged<MicrophoneInputUnit>.fromOpaque(context).takeUnretainedValue()
        AudioGraphQueue.shared.async { input.formatChanged() }
    }

    /// Runs on Core Audio's input thread.
    private func render(flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, time: UnsafePointer<AudioTimeStamp>,
                        bus: UInt32, frames: UInt32) -> OSStatus {
        guard frames <= buffer.frameCapacity, let receive else { return noErr }
        // Setting the length sizes every channel's buffer for this callback (reading `mutableAudioBufferList` resets
        // the byte sizes to the length, so the length has to come first).
        buffer.frameLength = frames
        let status = AudioUnitRender(unit, flags, time, bus, frames, buffer.mutableAudioBufferList)
        guard status == noErr else { return status }
        receive(buffer)
        return noErr
    }

    /// Runs on `AudioGraphQueue`. When the device's own format changes, the unit is reopened in the new one: a few
    /// milliseconds are lost instead of the rest of the recording.
    private func formatChanged() {
        lock.lock(); let active = running && !disposed; lock.unlock()
        guard active, let current = try? Self.hardwareFormat(unit),
              current.sampleRate != format.sampleRate || current.channelCount != format.channelCount else { return }
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        do {
            (format, buffer) = try Self.configure(unit)
            try Self.check(AudioUnitInitialize(unit))
            try Self.check(AudioOutputUnitStart(unit))
            Self.log.info("microphone format changed to \(current.sampleRate, privacy: .public) Hz; reopened")
        } catch {
            Self.log.error("microphone could not reopen after a format change")
        }
    }

    /// The device's input format, and Sayzen's float buffers at the same rate and channel count (the unit converts
    /// the sample format but not the rate).
    private static func configure(_ unit: AudioUnit) throws -> (AVAudioFormat, AVAudioPCMBuffer) {
        let hardware = try hardwareFormat(unit)
        guard let client = AVAudioFormat(standardFormatWithSampleRate: hardware.sampleRate, channels: hardware.channelCount),
              let buffer = AVAudioPCMBuffer(pcmFormat: client, frameCapacity: maximumFrames) else { throw CaptureError.cannotRecord }
        var description = client.streamDescription.pointee
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                                       &description, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)))
        return (client, buffer)
    }

    private static func hardwareFormat(_ unit: AudioUnit) throws -> (sampleRate: Double, channelCount: AVAudioChannelCount) {
        var description = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &description, &size))
        guard description.mSampleRate.isFinite, (1...384_000).contains(description.mSampleRate),
              (1...64).contains(description.mChannelsPerFrame) else { throw CaptureError.cannotRecord }
        return (description.mSampleRate, description.mChannelsPerFrame)
    }

    private static func check(_ status: OSStatus) throws { guard status == noErr else { throw CaptureError.cannotRecord } }
}
