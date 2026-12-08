import AVFoundation
import Foundation

/// Sayzen's interaction cues (Resources/Sounds). The session owner decides when a
/// transition warrants a cue and whether interaction sounds are enabled.
@MainActor final class InteractionSoundPlayer: NSObject, AVAudioPlayerDelegate {
    enum Cue: String, CaseIterable {
        case recordingStart = "recording-start"
        case recordingStop = "recording-stop"
        case recordingBlocked = "recording-blocked"
    }

    private let resourceRoot: URL?
    private var prepared: [Cue: AVAudioPlayer] = [:]
    private var playing: [ObjectIdentifier: AVAudioPlayer] = [:]
    private let scheduler = InteractionSoundScheduler()

    init(resourceRoot: URL? = Bundle.main.resourceURL) {
        self.resourceRoot = resourceRoot
        super.init()
    }

    func assetURL(for cue: Cue) -> URL? {
        resourceRoot?.appendingPathComponent("Sounds", isDirectory: true)
            .appendingPathComponent(cue.rawValue).appendingPathExtension("wav")
    }

    private var prewarmGeneration = 0
    private var prewarming = false
    /// Decodes and prepares the output without playing a sound. Loading remains
    /// optional so headless tests and disabled system integration open no output.
    /// The first audio output of a launch starts Core Audio, about 100 ms of work, so it runs off the main thread.
    func prewarm() {
        let wanted = Cue.allCases.filter { prepared[$0] == nil }.compactMap { cue in assetURL(for: cue).map { (cue, $0) } }
        guard !wanted.isEmpty, !prewarming else { return }
        prewarming = true
        let generation = prewarmGeneration
        Task.detached(priority: .utility) { [weak self] in
            let players = wanted.compactMap { cue, url in Self.preparedPlayer(url).map { (cue, $0) } }
            await MainActor.run { [weak self] in
                guard let self, self.prewarmGeneration == generation else { return }
                self.prewarming = false
                for (cue, player) in players where self.prepared[cue] == nil { player.delegate = self; self.prepared[cue] = player }
            }
        }
    }

    @discardableResult func play(_ cue: Cue, afterMilliseconds delay: UInt64 = 0) -> Bool {
        if delay > 0 {
            scheduler.schedule(delayMilliseconds: delay) { [weak self] in self?.play(cue) }
            return true
        }
        // Each trigger owns its own player: a stop cue must not cut a start cue.
        guard let player = prepared.removeValue(forKey: cue) ?? makePlayer(cue) else { return false }
        let id = ObjectIdentifier(player)
        playing[id] = player
        guard player.play() else { playing.removeValue(forKey: id); return false }
        // The prepared player is used up; the next one is decoded now, off the main thread, not at the next key press.
        prewarm()
        return true
    }

    func stopAll() {
        prewarmGeneration += 1; prewarming = false
        scheduler.cancelAll()
        for player in playing.values { player.stop() }
        playing.removeAll()
        prepared.removeAll()
    }

    private func makePlayer(_ cue: Cue) -> AVAudioPlayer? {
        guard let url = assetURL(for: cue), let player = Self.preparedPlayer(url) else { return nil }
        player.delegate = self
        return player
    }
    nonisolated private static func preparedPlayer(_ url: URL) -> AVAudioPlayer? {
        guard let player = try? AVAudioPlayer(contentsOf: url) else { return nil }
        player.volume = 1
        player.numberOfLoops = 0
        player.enableRate = false
        player.prepareToPlay()
        return player
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let id = ObjectIdentifier(player)
        Task { @MainActor [weak self] in self?.playing.removeValue(forKey: id) }
    }
    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let id = ObjectIdentifier(player)
        Task { @MainActor [weak self] in self?.playing.removeValue(forKey: id) }
    }
}
