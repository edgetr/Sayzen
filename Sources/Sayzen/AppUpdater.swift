import AppKit
import Foundation
import Sparkle

/// Sayzen's updates, through Sparkle, shown only in Sayzen's own window: Sparkle's window never opens. The feed
/// (SUFeedURL in Info.plist) is the appcast attached to the latest release in edgetr/sayzen-releases; every update is
/// verified against SUPublicEDKey and must be signed with the same certificate as the running app.
///
/// Updates download quietly as soon as a check finds one, and the sidebar then offers Update (its notes on hover):
/// choosing it restarts into the new version at once. If Sparkle can't download by itself, Update downloads it first,
/// showing its progress. Check for Updates… shows "Checking", then "Up to date" or the update, in the same place.
@MainActor final class AppUpdater: NSObject, SPUUpdaterDelegate {
    let availability = UpdateAvailability()
    private let driver: InAppUserDriver
    private var updater: SPUUpdater!
    private var probe: UpdateProbe!
    /// Brings Sayzen's window forward, where the update shows (Check for Updates… from the menu bar).
    var showWindow: (() -> Void)? { didSet { driver.showWindow = showWindow } }

    override init() {
        driver = InAppUserDriver(availability: availability)
        super.init()
        updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: self)
        updater.automaticallyDownloadsUpdates = true
        try? updater.start()
        probe = UpdateProbe(
            canProbe: { [weak self] in self.map { !$0.updater.sessionInProgress } ?? false },
            probe: { [weak self] in self?.updater.checkForUpdatesInBackground() })
        probe.start()
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.probe.returned() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.probe.returned() }
        }
    }

    /// Check for Updates… and Settings › About › Check now: the result shows in the sidebar.
    func checkNow() {
        showWindow?()
        if updater.canCheckForUpdates && !updater.sessionInProgress { updater.checkForUpdates() }
    }

    /// The sidebar's Update: restarts into a downloaded update, or downloads one first.
    func install() { driver.install() }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) { availability.notFound() }

    /// The test-update script's feed (scripts/test-update.mjs), the one address besides Info.plist's that may be used.
    nonisolated static let testFeed = "http://127.0.0.1:8765/appcast.xml"
    /// Sparkle would take any SUFeedURL from the user defaults, which any program of this user can write, and the feed
    /// itself isn't signed: its notes are shown in the sidebar. Only the published feed, or the local test feed, is
    /// used. (Each archive is still checked against SUPublicEDKey either way.)
    nonisolated static func feedURL(override: String?, bundled: String?) -> String? { override == testFeed ? override : bundled }
    func feedURLString(for updater: SPUUpdater) -> String? {
        Self.feedURL(override: UserDefaults.standard.string(forKey: "SUFeedURL"), bundled: Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String)
    }

    /// Downloaded quietly: Sayzen installs it when choosing Update, or by itself when it quits.
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        driver.downloaded(item, install: immediateInstallHandler)
        return true
    }

    /// The update's notes for the releases this Mac doesn't have yet.
    static func notes(_ item: SUAppcastItem) -> [ReleaseNotes.Block] {
        let installed = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        return ReleaseNotes.since(installed, ReleaseNotes.parse(item.itemDescription ?? ""))
    }
}

/// Sparkle's user interface, drawn by Sayzen's sidebar instead of Sparkle's windows: each step Sparkle reports
/// becomes a phase of `UpdateAvailability`, and the person's Update answers the step that is waiting.
@MainActor final class InAppUserDriver: NSObject, @preconcurrency SPUUserDriver {
    private let availability: UpdateAvailability
    var showWindow: (() -> Void)?
    /// An update was found and waits for Update, which downloads it.
    private var choose: ((SPUUserUpdateChoice) -> Void)?
    /// An update is downloaded; this installs it and relaunches.
    private var installNow: (() -> Void)?
    private var expected: UInt64 = 0, received: UInt64 = 0
    /// The person asked (Check for Updates…, or Update), so what happens next is shown, failures included.
    private var asked = false

    init(availability: UpdateAvailability) { self.availability = availability }

    func install() {
        if let installNow { self.installNow = nil; availability.installing(); installNow() }
        else if let choose { self.choose = nil; asked = true; availability.downloading(nil); choose(.install) }
    }

    func downloaded(_ item: SUAppcastItem, install: @escaping () -> Void) {
        installNow = install
        availability.ready(version: item.displayVersionString, notes: AppUpdater.notes(item))
    }

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) { asked = true; availability.checking() }

    func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        let version = appcastItem.displayVersionString, notes = AppUpdater.notes(appcastItem)
        asked = false
        switch state.stage {
        case .downloaded, .installing:
            installNow = { reply(.install) }; availability.ready(version: version, notes: notes)
        default:
            choose = reply; availability.found(version: version, notes: notes)
        }
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}

    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        if asked { availability.upToDate() } else { availability.notFound() }
        asked = false; acknowledgement()
    }

    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        // A quiet check that failed (no network) changes nothing; one the person asked for says so.
        if asked || availability.status.phase == .downloading || availability.status.phase == .installing {
            availability.failed(error.localizedDescription)
        }
        asked = false; choose = nil; acknowledgement()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) { expected = 0; received = 0; availability.downloading(0) }
    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) { expected = expectedContentLength }
    func showDownloadDidReceiveData(ofLength length: UInt64) {
        received += length
        if expected > 0 { availability.downloading(min(1, Double(received) / Double(expected)) * 0.9) }
    }
    func showDownloadDidStartExtractingUpdate() { availability.downloading(0.9) }
    func showExtractionReceivedProgress(_ progress: Double) { availability.downloading(0.9 + 0.1 * min(1, max(0, progress))) }

    /// The person chose Update before the download, so it installs as soon as it is ready.
    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) { availability.installing(); reply(.install) }

    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
        availability.installing()
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) { availability.reset(); acknowledgement() }

    func showUpdateInFocus() { showWindow?() }

    func dismissUpdateInstallation() {
        choose = nil
        if installNow == nil { availability.sessionEnded() }
    }
}

/// What the sidebar shows about updates, kept apart from Sparkle so the rules can be tested. A quiet check that
/// fails changes nothing; "Up to date" and a failure clear themselves after a few seconds.
@MainActor final class UpdateAvailability {
    enum Phase: String { case idle, checking, current, available, downloading, ready, installing, failed }
    struct Status: Equatable {
        var phase: Phase = .idle
        var version: String?
        /// What the update brings, shown when the pointer rests on the Update button.
        var notes: [ReleaseNotes.Block] = []
        /// 0…1 while downloading, when the size is known.
        var progress: Double?
        var message: String?
        static let none = Status()
        var available: Bool { [.available, .downloading, .ready, .installing].contains(phase) }
        var payload: [String: Any] {
            ["phase": phase.rawValue, "available": available, "version": version.map { $0 as Any } ?? NSNull(), "notes": notes.map(\.payload),
             "progress": progress.map { $0 as Any } ?? NSNull(), "message": message.map { $0 as Any } ?? NSNull()]
        }
    }

    static let noticeSeconds: Double = 4
    private(set) var status = Status.none
    var onChange: ((Status) -> Void)?
    /// Waits before clearing "Up to date" or a failure; tests run it at once.
    var clearAfter: (Double, @escaping @MainActor () -> Void) -> Void = { delay, work in
        Task { @MainActor in try? await Task.sleep(for: .seconds(delay)); work() }
    }

    func checking() { if !status.available { update(Status(phase: .checking)) } }

    func found(version: String, notes: [ReleaseNotes.Block] = []) {
        guard ![.downloading, .ready, .installing].contains(status.phase) else { return }
        update(Status(phase: .available, version: Self.trimmed(version), notes: notes))
    }

    func ready(version: String, notes: [ReleaseNotes.Block] = []) {
        update(Status(phase: .ready, version: Self.trimmed(version), notes: notes))
    }

    func downloading(_ progress: Double?) {
        var next = status; next.phase = .downloading; next.progress = progress; next.message = nil
        update(next)
    }

    func installing() { var next = status; next.phase = .installing; next.progress = nil; update(next) }

    /// A finished check with nothing newer: an offer it made before is gone.
    func notFound() { if [.available, .checking].contains(status.phase) { update(.none) } }

    func upToDate() {
        update(Status(phase: .current))
        clearAfter(Self.noticeSeconds) { [weak self] in if self?.status.phase == .current { self?.update(.none) } }
    }

    func failed(_ message: String) {
        var next = status; next.phase = .failed; next.progress = nil; next.message = message
        update(next)
        clearAfter(Self.noticeSeconds * 2) { [weak self] in if self?.status.phase == .failed { self?.update(.none) } }
    }

    /// Sparkle closed its session: a check or download still showing has ended without a result.
    func sessionEnded() { if [.checking, .downloading, .available].contains(status.phase) { update(.none) } }

    func reset() { update(.none) }

    private static func trimmed(_ version: String) -> String? {
        let value = version.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private func update(_ next: Status) {
        guard next != status else { return }
        status = next
        onChange?(next)
    }
}

/// The release notes in an appcast item, as plain text blocks. The feed's HTML is written by `scripts/release.mjs`
/// (headings, lists and paragraphs only); pages never receive HTML, so tags are dropped and only text is kept.
enum ReleaseNotes {
    struct Block: Equatable {
        enum Kind: String { case version, heading, item, text }
        var kind: Kind
        var text: String
        var payload: [String: Any] { ["kind": kind.rawValue, "text": text] }
    }

    static let maxBlocks = 120

    static func parse(_ html: String) -> [Block] {
        guard let element = try? NSRegularExpression(pattern: "<(h[1-6]|li|p)\\b[^>]*>([\\s\\S]*?)</\\1\\s*>", options: [.caseInsensitive]) else { return [] }
        let source = html as NSString
        var blocks: [Block] = []
        for match in element.matches(in: html, range: NSRange(location: 0, length: source.length)) {
            let tag = source.substring(with: match.range(at: 1)).lowercased()
            let text = plain(source.substring(with: match.range(at: 2)))
            guard !text.isEmpty else { continue }
            // A release's own notes start under "<h2>Sayzen 1.2.3</h2>" (scripts/release.mjs).
            if tag == "h2", text.hasPrefix("Sayzen "), case let version = text.dropFirst(7),
               !version.isEmpty, version.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }) {
                blocks.append(Block(kind: .version, text: String(version))); continue
            }
            blocks.append(Block(kind: tag == "li" ? .item : tag == "p" ? .text : .heading, text: String(text.prefix(400))))
            if blocks.count == maxBlocks { break }
        }
        return blocks
    }

    /// The notes of the releases newer than `installed`, newest first, so someone who skipped releases reads what each
    /// brought, and nothing they already have. Notes without version sections are kept whole.
    static func since(_ installed: String, _ blocks: [Block]) -> [Block] {
        guard blocks.contains(where: { $0.kind == .version }) else { return blocks }
        var kept: [Block] = [], keeping = false
        for block in blocks {
            if block.kind == .version { keeping = isNewer(block.text, than: installed) }
            if keeping { kept.append(block) }
        }
        return kept
    }

    static func isNewer(_ version: String, than other: String) -> Bool {
        let (left, right) = (version.split(separator: ".").map { Int($0) ?? 0 }, other.split(separator: ".").map { Int($0) ?? 0 })
        for index in 0..<max(left.count, right.count) {
            let (a, b) = (index < left.count ? left[index] : 0, index < right.count ? right[index] : 0)
            if a != b { return a > b }
        }
        return false
    }

    /// Text without tags, with the common entities decoded and runs of white space collapsed.
    static func plain(_ fragment: String) -> String {
        var text = fragment.replacingOccurrences(of: "<br\\s*/?>", with: " ", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
        for (entity, character) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&nbsp;", " "), ("&amp;", "&")] {
            text = text.replacingOccurrences(of: entity, with: character)
        }
        return text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Asks Sparkle quietly whether an update exists: once a little after launch, so it never slows the launch, then
/// every 20 minutes, and when the person comes back to Sayzen or the Mac wakes if the last ask was a couple of
/// minutes ago. Each ask is one small download of the feed. It waits while Sparkle is already busy (its window is
/// open or a check is running).
@MainActor final class UpdateProbe {
    typealias Schedule = @MainActor (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> Void

    static let launchDelay: TimeInterval = 8
    static let interval: TimeInterval = 20 * 60
    /// Coming back to Sayzen, or the Mac waking, asks again only when the last ask is at least this old.
    static let returnInterval: TimeInterval = 2 * 60

    private let canProbe: () -> Bool
    private let probe: () -> Void
    private let schedule: Schedule
    private let now: () -> Date
    private var started = false
    private var stopped = false
    private var lastProbe: Date?

    init(canProbe: @escaping () -> Bool, probe: @escaping () -> Void, schedule: @escaping Schedule = UpdateProbe.afterDelay, now: @escaping () -> Date = Date.init) {
        self.canProbe = canProbe; self.probe = probe; self.schedule = schedule; self.now = now
    }

    /// The person came back to Sayzen (it became the active app): ask now unless an ask was recent.
    func returned() {
        guard started, !stopped, let lastProbe, now().timeIntervalSince(lastProbe) >= Self.returnInterval else { return }
        ask()
    }

    func start() {
        guard !started else { return }
        started = true
        schedule(Self.launchDelay) { [weak self] in self?.fire() }
    }

    func stop() { stopped = true }

    private func ask() {
        guard canProbe() else { return }
        lastProbe = now(); probe()
    }

    private func fire() {
        guard !stopped else { return }
        ask()
        schedule(Self.interval) { [weak self] in self?.fire() }
    }

    static func afterDelay(_ delay: TimeInterval, _ work: @escaping @MainActor @Sendable () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            work()
        }
    }
}

/// After an update the Dock can keep showing the icon it cached for the old version (a new icon only appears once the
/// app is removed from the Dock and added again). On the first launch of a new version, Sayzen re-registers its bundle
/// with Launch Services, so Finder and the Dock read the new icon, and shows that icon on its own Dock tile right away.
enum IconRefresh {
    static let key = "last-launched-version"

    /// A version different from the one launched last; the very first launch has nothing cached to refresh.
    static func isNewVersion(previous: String?, current: String) -> Bool { previous.map { $0 != current } ?? false }

    @MainActor static func afterUpdate(bundle: Bundle = .main, defaults: UserDefaults = .standard) {
        guard let current = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return }
        let previous = defaults.string(forKey: key)
        defaults.set(current, forKey: key)
        guard isNewVersion(previous: previous, current: current) else { return }
        let url = bundle.bundleURL
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        LSRegisterURL(url as CFURL, true)
        NSWorkspace.shared.noteFileSystemChanged(url.path)
        if let icon = bundle.url(forResource: "AppIcon", withExtension: "icns").flatMap(NSImage.init(contentsOf:)) { NSApp.applicationIconImage = icon }
    }
}
