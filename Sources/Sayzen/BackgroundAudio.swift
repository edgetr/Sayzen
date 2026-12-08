import CoreAudio
import Foundation

struct OutputVolumePoint: Hashable {
    let device: AudioObjectID
    let uid: String
    let channel: AudioObjectPropertyElement
}

/// A temporary volume lease: manual changes take ownership away from us.
/// With a queue, the CoreAudio reads and writes run there instead of on the main thread.
@MainActor final class BackgroundAudio {
    private final class Leases: @unchecked Sendable {
        var items: [(point: OutputVolumePoint, original: Float, reduced: Float)] = []
    }
    private let points: () -> [OutputVolumePoint]
    private let read: (OutputVolumePoint) -> Float?
    private let write: (OutputVolumePoint, Float) -> Bool
    private let queue: DispatchQueue?
    private let leases = Leases()
    private var active = false
    init(points: @escaping () -> [OutputVolumePoint] = SystemOutputVolume.points,
         read: @escaping (OutputVolumePoint) -> Float? = SystemOutputVolume.read,
         write: @escaping (OutputVolumePoint, Float) -> Bool = SystemOutputVolume.write,
         queue: DispatchQueue? = nil) {
        self.points = points; self.read = read; self.write = write; self.queue = queue
    }
    func update(recording: Bool, enabled: Bool) {
        let shouldReduce = recording && enabled
        guard shouldReduce != active else { return }
        active = shouldReduce
        let points = self.points, read = self.read, write = self.write, leases = self.leases
        perform(wait: false) {
            if shouldReduce {
                leases.items = points().compactMap { point in
                    guard let value = read(point), value.isFinite, value > 0 else { return nil }
                    guard write(point, value * 0.2) else { return nil }
                    // What the device kept, not what was asked: many round to their own volume steps, and restoring
                    // compares against this to tell our change from the person's.
                    guard let reduced = read(point), reduced.isFinite else { return (point, value, value * 0.2) }
                    return (point, value, reduced)
                }
            } else { Self.restore(leases, read: read, write: write) }
        }
    }
    /// Waits for the restore, so quitting never leaves other apps quiet.
    func restore() {
        let read = self.read, write = self.write, leases = self.leases
        perform(wait: true) { Self.restore(leases, read: read, write: write) }
        active = false
    }
    nonisolated private static func restore(_ leases: Leases, read: (OutputVolumePoint) -> Float?, write: (OutputVolumePoint, Float) -> Bool) {
        for lease in leases.items {
            guard let current = read(lease.point), abs(current - lease.reduced) < 0.005 else { continue }
            _ = write(lease.point, lease.original)
        }
        leases.items.removeAll()
    }
    /// The work only touches `leases` and the injected volume functions, and only ever on this one serial queue.
    private struct SerialWork: @unchecked Sendable { let run: () -> Void }
    private func perform(wait: Bool, _ work: @escaping () -> Void) {
        guard let queue else { work(); return }
        let job = SerialWork(run: work)
        if wait { queue.sync { job.run() } } else { queue.async { job.run() } }
    }
}

enum SystemOutputVolume {
    static func points() -> [OutputVolumePoint] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioObjectID(0), size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              let uid = uid(device) else { return [] }
        func available(_ channel: AudioObjectPropertyElement) -> Bool {
            var address = volumeAddress(channel), settable = DarwinBoolean(false)
            return AudioObjectHasProperty(device, &address) && AudioObjectIsPropertySettable(device, &address, &settable) == noErr && settable.boolValue
        }
        let channels: [AudioObjectPropertyElement] = available(kAudioObjectPropertyElementMain) ? [kAudioObjectPropertyElementMain] : [1, 2].filter(available)
        return channels.map { .init(device: device, uid: uid, channel: $0) }
    }
    static func read(_ point: OutputVolumePoint) -> Float? {
        guard uid(point.device) == point.uid else { return nil }
        var address = volumeAddress(point.channel), value: Float32 = 0, size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(point.device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }
    static func write(_ point: OutputVolumePoint, _ value: Float) -> Bool {
        guard uid(point.device) == point.uid else { return false }
        var address = volumeAddress(point.channel), value = max(0, min(1, value))
        return AudioObjectSetPropertyData(point.device, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr
    }
    private static func volumeAddress(_ channel: AudioObjectPropertyElement) -> AudioObjectPropertyAddress {
        .init(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput, mElement: channel)
    }
    private static func uid(_ device: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?, size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}
