// Main-actor pasteboard monitor coordinating polling pace, privacy exclusions, and source attribution.
//
// Delegates concurrent history queries and archive persistence to `ClipboardHistoryStore` so this
// monitor drops `@unchecked Sendable` and invalidates its run-loop timers directly in `isolated deinit`.

import AppKit

/// Polls the system pasteboard on the main actor, enforces privacy exclusions and source validation,
/// and forwards accepted clips to `ClipboardHistoryStore`.
final class ClipboardManager {
    /// Posted only when macOS clipboard read access transitions so launcher status copy updates immediately.
    static let readAccessDidChange = Notification.Name("sweetmx.clipboardReadAccess.didChange")
    /// Posted after history changes so views refresh without polling; shared so poster and observers cannot drift.
    static let historyDidUpdate = ClipboardHistoryStore.historyDidUpdate
    /// Persists the user's capture pause choice across launches.
    static let capturePausedKey = "ClipboardCapturePaused"

    /// Share of the expiry sweep interval the system may delay a sweep by. Reads already hide expired clips,
    /// so only the on-disk removal waits a few minutes against a retention of days, and the slack lets macOS
    /// fold the wakeup into one it already has; Apple's energy guide suggests at least 10%.
    private static let expiryToleranceFraction = 0.1
    /// Longest bundle id accepted from a pasteboard declaration. The source is written by other apps, so
    /// anything longer than a real bundle id is not trusted or stored.
    private static let maximumBundleIDLength = 255
    /// Characters a bundle id may contain: Apple's CFBundleIdentifier rule plus the underscore, which
    /// third-party apps ship with in practice. A declaration with others is ignored rather than shown.
    private static let bundleIDCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._")

    /// How often the clipboard is polled. macOS has no change notification, so the poll runs all day;
    /// its wakeups cost energy, while each check itself costs less than a microsecond.
    private enum CapturePace {
        /// The panel is hidden nearly all day, so this rate sets the idle cost. Half a second keeps two
        /// wakeups per second at most, and the 50% tolerance lets macOS fold them into other wakeups.
        /// A slower poll widens the window in which the user switches apps before a copy is seen, so the
        /// guessed "Copied from" app is more often wrong; this rate keeps that window under a second.
        case hidden
        /// The open list should show a new copy almost at once, and the panel is open only briefly.
        /// Tolerance stays at the 10% that macOS suggests as the minimum for a timer.
        case visible

        var interval: TimeInterval {
            switch self {
            case .hidden: 0.5
            case .visible: 0.2
            }
        }

        var tolerance: TimeInterval {
            switch self {
            case .hidden: 0.25
            case .visible: 0.02
            }
        }
    }

    /// Keep private, temporary, and generated content out of user copy history (`nspasteboard.org` conventions).
    private let excludedTypes: Set<NSPasteboard.PasteboardType> = [
        NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
        NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
        .generatedClipboardContent,
    ]

    /// Thread-safe history store shared with off-main clipboard search tasks.
    let historyStore: ClipboardHistoryStore
    /// Injected so tests script change counts, types, and read access without touching the system clipboard.
    private let pasteboard: PasteboardProtocol
    /// Reads who has focus when a clip is captured. Injected so tests do not depend on the machine's
    /// frontmost app; the default asks the workspace, which names the app the user copied from because
    /// the launcher panel never activates SweetMX. For the same reason a copy from the launcher's own
    /// preview would be credited to the app behind it, so the preview declares SweetMX as its source.
    private let frontmostBundleID: @MainActor () -> String?
    /// SweetMX's own bundle id. A copy that names SweetMX as its source (preview text) or is made while
    /// SweetMX is in front has no meaningful origin, and crediting the launcher would be a false
    /// "Copied from".
    private let ownBundleID: String?
    /// Optional so isolated tests and non-persisting contexts avoid writing user defaults.
    private let capturePreferences: UserDefaults?
    private(set) var isCapturePaused: Bool
    /// Cursor of the latest observed pasteboard change, preventing duplicate reads and skipping denied periods.
    private var lastChangeCount = 0
    /// Cached permission state so transitions trigger one notification and recovery gating stays consistent.
    private(set) var readAccess: ClipboardReadAccess
    /// Picks the poll rate; kept even while paused so resuming starts at the rate the panel needs.
    private var capturePace = CapturePace.hidden
    private var monitoringTimer: Timer?
    private var expiryTimer: Timer?

    /// Starts polling (unless previously paused) and schedules hourly expiry sweeps.
    /// `loadSynchronously` lets callers defer disk loading off the calling thread when startup latency matters.
    init(
        pasteboard: PasteboardProtocol = SystemPasteboard(),
        fileSystem: FileSystemProtocol = SystemFileManager(),
        capturePreferences: UserDefaults? = nil,
        loadSynchronously: Bool = true,
        frontmostBundleID: @escaping @MainActor () -> String? = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier },
        ownBundleID: String? = Bundle.main.bundleIdentifier
    ) {
        self.frontmostBundleID = frontmostBundleID
        self.ownBundleID = ownBundleID
        self.pasteboard = pasteboard
        readAccess = pasteboard.readAccess
        self.capturePreferences = capturePreferences
        isCapturePaused = capturePreferences?.bool(forKey: Self.capturePausedKey) ?? false
        historyStore = ClipboardHistoryStore(fileSystem: fileSystem, loadSynchronously: loadSynchronously)

        // Respect a previous pause before scheduling the first clipboard read.
        if !isCapturePaused {
            startMonitoring()
        }

        // Expiry continues even when the clipboard monitor is paused.
        expiryTimer = Timer.scheduledTimer(withTimeInterval: ClipboardHistoryLimits.expirySweepInterval, repeats: true) { [weak self] _ in
            // Scheduled on the main run loop, which the compiler cannot see through the Sendable block.
            MainActor.assumeIsolated { self?.historyStore.pruneExpiredHistory() }
        }
        expiryTimer?.tolerance = ClipboardHistoryLimits.expirySweepInterval * Self.expiryToleranceFraction
    }

    /// Invalidates run-loop timers directly on the main actor where they were scheduled.
    isolated deinit {
        monitoringTimer?.invalidate()
        expiryTimer?.invalidate()
    }

    // MARK: - Store Facade

    /// Flushes any coalesced history save synchronously before exit or deterministic test assertions.
    func flushPendingPersistence() {
        historyStore.flushPendingPersistence()
    }

    /// Returns all unexpired clips in newest-first order.
    func getHistory() -> [ClipboardItem] {
        historyStore.getHistory()
    }

    /// Persists a confirmed single-clip or clear-all removal before pruning in-memory history.
    func removeHistory(_ removal: ClipboardHistoryRemoval, completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        historyStore.removeHistory(removal, completion: completion)
    }

    /// Searches history and returns matching clips ordered by relevance and recency.
    func searchHistory(query: String) -> [ClipboardItem] {
        historyStore.searchHistory(query: query)
    }

    /// Searches history returning full match results (score + indices) to avoid duplicate fuzzy matching.
    func searchHistoryWithMatches(query: String, isCancelled: () -> Bool = { false }) -> [ClipboardSearchMatch] {
        historyStore.searchHistoryWithMatches(query: query, isCancelled: isCancelled)
    }

    // MARK: - Capture & Pace Control

    /// Restart the monitor from the current change count so paused copies stay excluded.
    func toggleCapturePaused() {
        isCapturePaused.toggle()
        capturePreferences?.set(isCapturePaused, forKey: Self.capturePausedKey)
        if isCapturePaused {
            stopMonitoring()
        } else {
            refreshReadAccess()
            startMonitoring()
        }
    }

    /// The launcher calls this as it opens and closes, so the poll is fast only while the list is on screen.
    /// On opening, access is read again for the status line and a pending copy is taken at once: the app
    /// the user copied from is still in front, because the panel does not activate SweetMX.
    func setPanelVisible(_ visible: Bool) {
        let pace: CapturePace = visible ? .visible : .hidden
        guard pace != capturePace else { return }
        capturePace = pace
        if visible {
            // Check first: it judges a pending copy by the access seen before it, so a copy made while
            // denied is never imported just because access came back as the panel opened.
            checkForChanges()
            refreshReadAccess()
        }
        guard !isCapturePaused else { return }
        // Not `startMonitoring`: that skips copies made since the last tick, and they must still be taken.
        scheduleMonitoringTimer()
    }

    /// Allow tests to exercise one capture without depending on the timer's phase.
    func checkForChanges() {
        guard !isCapturePaused else { return }
        let change = pasteboard.changeCount
        let previouslyDenied = readAccess == .denied
        // Access matters only when there is a copy to read, and the panel re-reads it on opening for its
        // status line. While denied it is still read on every tick, so recovery is seen before the next
        // copy, and that copy is kept instead of being taken for one made while denied.
        if previouslyDenied || change != lastChangeCount {
            refreshReadAccess()
        }
        guard change != lastChangeCount else { return }
        lastChangeCount = change

        // Advance the cursor while denied so recovery cannot import copies from that period.
        guard !previouslyDenied, readAccess != .denied,
              let types = pasteboard.types,
              excludedTypes.isDisjoint(with: types),
              pasteboard.changeCount == change else { return }

        // Discard a payload if its privacy check belonged to a different clipboard change.
        guard let item = readSupportedClipboardItem(types: types), pasteboard.changeCount == change else { return }
        historyStore.record(item)
    }

    // MARK: - Private Monitoring Helpers

    private func startMonitoring() {
        lastChangeCount = pasteboard.changeCount
        scheduleMonitoringTimer()
    }

    /// Coalesces timer wakeups across the idle run loop and keeps polling active during menu tracking.
    private func scheduleMonitoringTimer() {
        // Replaces any running timer, so a pace change or a repeated start never leaves two polling.
        monitoringTimer?.invalidate()
        let timer = Timer(timeInterval: capturePace.interval, repeats: true) { [weak self] _ in
            // The timer runs on the main run loop, which the compiler cannot see through the Sendable block.
            MainActor.assumeIsolated { self?.checkForChanges() }
        }
        timer.tolerance = capturePace.tolerance
        RunLoop.main.add(timer, forMode: .common)
        monitoringTimer = timer
    }

    private func stopMonitoring() {
        monitoringTimer?.invalidate()
        monitoringTimer = nil
    }

    private func readSupportedClipboardItem(types: [NSPasteboard.PasteboardType]) -> ClipboardItem? {
        let source = captureSource(types: types)
        // Prefer PNG over TIFF when both exist, and check raw size before SHA-256 hashing inside `ClipboardItem`.
        if let image = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff) {
            guard image.count <= ClipboardHistoryLimits.imageBytes else { return nil }
            return ClipboardItem(imageData: image, sourceBundleID: source)
        }
        guard let text = pasteboard.string(forType: .string), !text.isEmpty,
              text.utf8.count <= ClipboardHistoryLimits.textBytes else { return nil }
        return ClipboardItem(content: text, sourceBundleID: source)
    }

    /// The declared source is exact, while the frontmost app is only a guess made at poll time, so a
    /// declaration wins. A declaration that is empty or malformed means the writer gave no usable origin,
    /// and guessing then would contradict it.
    private func captureSource(types: [NSPasteboard.PasteboardType]) -> String? {
        let candidate = types.contains(.clipSource)
            ? pasteboard.data(forType: .clipSource).flatMap(Self.validBundleID)
            : frontmostBundleID()
        return candidate == ownBundleID ? nil : candidate
    }

    /// Other apps write the declaration, so it is checked like any untrusted input before it is stored.
    /// The raw bytes are length-checked before decoding, so an oversized value is never turned into a
    /// string or scanned.
    private static func validBundleID(_ data: Data) -> String? {
        guard !data.isEmpty, data.count <= maximumBundleIDLength,
              let value = String(data: data, encoding: .utf8),
              value.unicodeScalars.allSatisfy(bundleIDCharacters.contains) else { return nil }
        return value
    }

    /// Posts `readAccessDidChange` only when permission actually transitions so observers avoid redundant refreshes.
    private func refreshReadAccess() {
        let access = pasteboard.readAccess
        guard access != readAccess else { return }
        readAccess = access
        NotificationCenter.default.post(name: Self.readAccessDidChange, object: self)
    }
}
