// Coordinates daily and manual release checks, preference throttling, and silent failure logging.
//
// Owns the `UpdateCheck.*` defaults keys reconciled by `AppSettingsReconciler`, guarantees zero
// network calls when automatic checks are off, settles briefly after launch/wake before checking
// overdue releases, resolves install source off the main actor, and drives `UpdateMenu`.

import AppKit
import Foundation
import OSLog

/// Stateful coordinator scheduling at-most-daily release checks and handling on-demand checks.
final class UpdateController {
    /// Preference key synced with `app-settings.json` by `AppSettingsReconciler`.
    static let enabledPreferenceKey = "UpdateCheck.enabled"
    /// Unix timestamp of the last check attempt (automatic) or completed manual check.
    static let lastCheckedAtKey = "UpdateCheck.lastCheckedAt"
    /// Canonical newer release cached across restarts while automatic checks remain enabled.
    static let lastKnownVersionKey = "UpdateCheck.lastKnownVersion"
    /// Minimum spacing between automatic checks (24 hours).
    static let checkInterval: TimeInterval = 24 * 60 * 60
    /// Grace window after launch before checking an overdue release so startup stays uncontended.
    static let launchSettleDelay: TimeInterval = 15
    /// Grace window after system wake so Wi-Fi/VPN reconnect before checking an overdue release.
    static let wakeSettleDelay: TimeInterval = 30
    /// Upper bound on timer coalescing slack for idle power efficiency.
    static let timerTolerance: TimeInterval = 60
    static let logCategory = "updates"

    /// Initiating source controlling pacing timestamps and whether UI feedback is shown.
    enum CheckTrigger: String {
        /// Scheduled launch, wake, or daily check; silent on up-to-date and failure.
        case automatic
        /// Explicit user check; surfaces up-to-date or update notices (failures remain silent).
        case manual
    }

    /// Current release availability surfaced to the status menu without sentinel flags.
    enum Availability: Equatable {
        case unknown
        case upToDate
        /// `installSource` may be `nil` briefly while lazy Caskroom detection completes for a cached update.
        case updateAvailable(version: ReleaseVersion, installSource: InstallSource?)
    }

    /// Immutable snapshot pushed to `UpdateMenu` whenever check status or availability changes.
    struct State: Equatable {
        let currentVersion: ReleaseVersion?
        let isAutomaticCheckEnabled: Bool
        let isChecking: Bool
        let availability: Availability
    }

    /// Outcomes surfaced to the user only for an explicit manual check; failures stay silent.
    enum ManualOutcome: Equatable {
        case updateAvailable(current: ReleaseVersion, latest: ReleaseVersion, source: InstallSource)
        case upToDate(current: ReleaseVersion)
    }

    private enum Constants {
        static let nanosecondsPerMillisecond: UInt64 = 1_000_000
        static let timerToleranceFraction = 0.1
    }

    /// Result bundle handed from the fetch task back to main, tagged with `generation` to drop stale replies.
    private struct CheckCompletion {
        let result: Result<ReleaseVersion, UpdateCheckError>
        let installSource: InstallSource?
        let currentVersion: ReleaseVersion
        let initialTrigger: CheckTrigger
        let generation: UInt64
        let elapsedMs: UInt64
    }

    /// Single-subscriber UI observers wired by `UpdateMenu`.
    var onStateChange: ((State) -> Void)?
    var onManualOutcome: ((ManualOutcome) -> Void)?

    private let currentVersion: ReleaseVersion?
    private let fetcher: any UpdateReleaseFetching
    private let preferences: UserDefaults
    private let now: () -> Date
    private let detectInstallSource: @Sendable () -> InstallSource
    private let wakeNotificationCenter: NotificationCenter
    private let launchSettleDelay: TimeInterval
    private let wakeSettleDelay: TimeInterval
    private let logger = Logger(subsystem: LogSubsystem.name, category: UpdateController.logCategory)

    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var inFlightTask: Task<Void, Never>?
    private var inFlightTrigger: CheckTrigger?
    /// Shared in-flight Caskroom lookup so concurrent callers await one scan instead of duplicating I/O.
    private var installSourceTask: Task<InstallSource, Never>?
    /// Wrapping token incremented on start, disable, and teardown to discard stale task completions.
    private var checkGeneration: UInt64 = 0
    private var availability: Availability = .unknown
    private var resolvedInstallSource: InstallSource?
    private var hasStarted = false
    /// Suppresses timers, fetches, and callbacks while stopped; reset if `start()` is called again.
    private var isStopped = false
    /// Tracks whether automatic timer/observer wiring is active so preference refreshes skip no-ops.
    private var isAutomaticActive = false
    /// Suppresses repeating identical error logs across retries until a check succeeds.
    private var lastLoggedFailureKey: String?

    var isAutomaticCheckEnabled: Bool {
        guard preferences.object(forKey: Self.enabledPreferenceKey) != nil else { return true }
        return preferences.bool(forKey: Self.enabledPreferenceKey)
    }

    var currentState: State {
        State(
            currentVersion: currentVersion,
            isAutomaticCheckEnabled: isAutomaticCheckEnabled,
            isChecking: inFlightTask != nil,
            availability: availability
        )
    }

    init(
        currentVersion: ReleaseVersion? = ReleaseVersion.current(),
        fetcher: any UpdateReleaseFetching = GitHubReleaseFetcher(),
        preferences: UserDefaults = .standard,
        now: @escaping () -> Date = Date.init,
        detectInstallSource: @escaping @Sendable () -> InstallSource = { InstallSource.detect() },
        wakeNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        launchSettleDelay: TimeInterval = UpdateController.launchSettleDelay,
        wakeSettleDelay: TimeInterval = UpdateController.wakeSettleDelay
    ) {
        self.currentVersion = currentVersion
        self.fetcher = fetcher
        self.preferences = preferences
        self.now = now
        self.detectInstallSource = detectInstallSource
        self.wakeNotificationCenter = wakeNotificationCenter
        self.launchSettleDelay = Self.clampDelay(launchSettleDelay, fallback: UpdateController.launchSettleDelay)
        self.wakeSettleDelay = Self.clampDelay(wakeSettleDelay, fallback: UpdateController.wakeSettleDelay)
    }

    /// Sanitizes injected delays so `NaN`, infinite, or negative values cannot schedule invalid timers.
    private static func clampDelay(_ delay: TimeInterval, fallback: TimeInterval) -> TimeInterval {
        let resolved = delay.isFinite ? delay : fallback
        return max(0, resolved)
    }

    /// Cancels timers, observers, and tasks directly on the main actor where they were created.
    isolated deinit {
        tearDownAllBackgroundWork()
    }

    /// Starts automatic scheduling when enabled; guarantees zero network work when disabled.
    func start() {
        isStopped = false
        hasStarted = true
        if isAutomaticCheckEnabled {
            activateAutomaticChecks(minimumDelay: launchSettleDelay)
        } else {
            isAutomaticActive = false
            availability = .unknown
            publishState()
        }
    }

    /// Cancels timers, observers, and any running fetch on app exit.
    func stop() {
        isStopped = true
        isAutomaticActive = false
        tearDownAllBackgroundWork()
    }

    /// Persists the user's automatic-check toggle and cancels or starts scheduled checks immediately.
    func setAutomaticCheckEnabled(_ enabled: Bool) {
        preferences.set(enabled, forKey: Self.enabledPreferenceKey)
        guard !isStopped else { return }
        if enabled {
            activateAutomaticChecks(minimumDelay: 0)
        } else {
            deactivateAutomaticChecks()
        }
    }

    /// Reconciles live timer/observer state if `UpdateCheck.enabled` changed externally via `defaults`.
    func refreshFromPreferences() {
        guard hasStarted, !isStopped else { return }
        let enabled = isAutomaticCheckEnabled
        if enabled != isAutomaticActive {
            if enabled {
                activateAutomaticChecks(minimumDelay: 0)
            } else {
                deactivateAutomaticChecks()
            }
        } else {
            publishState()
        }
    }

    /// Runs an on-demand check immediately, coalescing with any already running check.
    func checkNow() {
        guard !isStopped, currentVersion != nil else { return }
        if inFlightTask != nil {
            inFlightTrigger = .manual
            return
        }
        startCheck(trigger: .manual)
    }

    /// Resolves install source before presenting notice UI so clicking a cached update item
    /// right after launch never races with background Caskroom detection.
    func resolveAvailableUpdate() async -> (current: ReleaseVersion, latest: ReleaseVersion, source: InstallSource)? {
        guard !isStopped,
              let currentVersion,
              case .updateAvailable = availability
        else {
            return nil
        }
        let source = await resolveInstallSourceIfNeeded()
        guard !isStopped,
              case let .updateAvailable(latest, _) = availability
        else {
            return nil
        }
        return (current: currentVersion, latest: latest, source: source)
    }

    /// Computes remaining delay until the next automatic check without mutating preferences.
    func nextCheckDelay(now currentDate: Date) -> TimeInterval {
        guard let lastTimestamp = preferences.object(forKey: Self.lastCheckedAtKey) as? Double,
              lastTimestamp.isFinite,
              lastTimestamp > 0
        else {
            return 0
        }
        let elapsed = currentDate.timeIntervalSince(Date(timeIntervalSince1970: lastTimestamp))
        // Treat future timestamps (clock jumped backward) conservatively until scheduling rewinds them.
        guard elapsed >= 0 else {
            return Self.checkInterval
        }
        return max(0, Self.checkInterval - elapsed)
    }

    // MARK: - Scheduling & Execution

    private func activateAutomaticChecks(minimumDelay: TimeInterval) {
        if case let .updateAvailable(existing, _) = availability,
           let currentVersion,
           existing > currentVersion
        {
            preferences.set(existing.canonical, forKey: Self.lastKnownVersionKey)
        } else {
            restoreCachedUpdateIfNewer()
        }
        if case .updateAvailable(_, nil) = availability {
            scheduleLazyInstallSourceResolution()
        }
        isAutomaticActive = true
        installWakeObserver()
        publishState()
        scheduleAutomaticCheck(minimumDelay: minimumDelay)
    }

    /// Disables automatic scheduling and clears `lastKnownVersionKey` so turning checks off leaves no stale badge.
    private func deactivateAutomaticChecks() {
        isAutomaticActive = false
        preferences.removeObject(forKey: Self.lastKnownVersionKey)
        timer?.invalidate()
        timer = nil
        removeWakeObserver()
        if inFlightTrigger == .automatic {
            checkGeneration &+= 1
            inFlightTask?.cancel()
            inFlightTask = nil
            inFlightTrigger = nil
        }
        availability = .unknown
        publishState()
    }

    private func scheduleAutomaticCheck(minimumDelay: TimeInterval) {
        guard !isStopped, isAutomaticCheckEnabled, currentVersion != nil, inFlightTask == nil else {
            return
        }
        let currentDate = now()
        resetBackwardClockSkewIfNeeded(now: currentDate)
        let delay = max(minimumDelay, nextCheckDelay(now: currentDate))
        if delay <= 0 {
            startCheck(trigger: .automatic)
        } else {
            scheduleTimer(delay: delay)
        }
    }

    private func resetBackwardClockSkewIfNeeded(now currentDate: Date) {
        guard let lastTimestamp = preferences.object(forKey: Self.lastCheckedAtKey) as? Double,
              lastTimestamp.isFinite,
              lastTimestamp > 0,
              currentDate.timeIntervalSince1970 < lastTimestamp
        else {
            return
        }
        preferences.set(currentDate.timeIntervalSince1970, forKey: Self.lastCheckedAtKey)
    }

    private func scheduleTimer(delay: TimeInterval) {
        timer?.invalidate()
        guard !isStopped, isAutomaticCheckEnabled, currentVersion != nil else { return }
        let nextTimer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            // Scheduled on the main run loop, which Swift cannot infer through the Sendable closure.
            MainActor.assumeIsolated {
                self?.handleTimerFired()
            }
        }
        nextTimer.tolerance = min(Self.timerTolerance, delay * Constants.timerToleranceFraction)
        // `.common` keeps scheduled checks firing even while a menu stays open.
        RunLoop.main.add(nextTimer, forMode: .common)
        timer = nextTimer
    }

    private func handleTimerFired() {
        timer = nil
        scheduleAutomaticCheck(minimumDelay: 0)
    }

    private func installWakeObserver() {
        guard wakeObserver == nil, currentVersion != nil else { return }
        wakeObserver = wakeNotificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.scheduleAutomaticCheck(minimumDelay: self.wakeSettleDelay)
            }
        }
    }

    private func removeWakeObserver() {
        if let wakeObserver {
            wakeNotificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    private func startCheck(trigger: CheckTrigger) {
        guard !isStopped, let currentVersion else { return }
        checkGeneration &+= 1
        let generation = checkGeneration
        let startedAt = DispatchTime.now().uptimeNanoseconds
        inFlightTrigger = trigger
        if trigger == .automatic {
            // Stamp attempt up front so abrupt exits or offline loops respect once-per-day pacing.
            recordCheckTimestamp()
        }
        inFlightTask = Task { [weak self, fetcher] in
            let result = await fetcher.fetchLatestRelease()
            guard let self, !Task.isCancelled else { return }
            // Avoid Caskroom disk I/O unless a newer release was actually found.
            let source: InstallSource? = if case let .success(latest) = result, latest > currentVersion {
                await resolveInstallSourceIfNeeded()
            } else {
                nil
            }
            guard !Task.isCancelled else { return }
            let elapsedMs = (DispatchTime.now().uptimeNanoseconds - startedAt) / Constants.nanosecondsPerMillisecond
            finishCheck(CheckCompletion(
                result: result,
                installSource: source,
                currentVersion: currentVersion,
                initialTrigger: trigger,
                generation: generation,
                elapsedMs: elapsedMs
            ))
        }
        publishState()
    }

    private func finishCheck(_ completion: CheckCompletion) {
        guard !isStopped, checkGeneration == completion.generation else { return }
        let finalTrigger = inFlightTrigger ?? completion.initialTrigger
        inFlightTask = nil
        inFlightTrigger = nil

        switch completion.result {
        case let .success(latest):
            lastLoggedFailureKey = nil
            // Manual checks stamp only on success so a transient failure does not defer daily checks.
            if completion.initialTrigger == .manual {
                recordCheckTimestamp()
            }
            applySuccessfulVersion(
                latest,
                installSource: completion.installSource,
                currentVersion: completion.currentVersion,
                finalTrigger: finalTrigger
            )
        case let .failure(error):
            logFailureOnce(error, trigger: finalTrigger, elapsedMs: completion.elapsedMs)
            if isAutomaticCheckEnabled, timer == nil {
                let remaining = nextCheckDelay(now: now())
                scheduleTimer(delay: remaining > 0 ? remaining : Self.checkInterval)
            }
            publishState()
        }
    }

    private func applySuccessfulVersion(
        _ latest: ReleaseVersion,
        installSource: InstallSource?,
        currentVersion: ReleaseVersion,
        finalTrigger: CheckTrigger
    ) {
        // Drop in-flight automatic results if the user disabled auto-checks before completion.
        guard isAutomaticCheckEnabled || finalTrigger == .manual else {
            publishState()
            return
        }
        guard latest > currentVersion else {
            preferences.removeObject(forKey: Self.lastKnownVersionKey)
            availability = .upToDate
            publishState()
            if finalTrigger == .manual {
                onManualOutcome?(.upToDate(current: currentVersion))
            }
            return
        }

        let source = installSource ?? resolvedInstallSource ?? .releaseDownload
        if isAutomaticCheckEnabled {
            preferences.set(latest.canonical, forKey: Self.lastKnownVersionKey)
        }
        availability = .updateAvailable(version: latest, installSource: source)
        publishState()
        if finalTrigger == .manual {
            onManualOutcome?(.updateAvailable(current: currentVersion, latest: latest, source: source))
        }
    }

    private func recordCheckTimestamp() {
        preferences.set(now().timeIntervalSince1970, forKey: Self.lastCheckedAtKey)
        if isAutomaticCheckEnabled {
            scheduleTimer(delay: Self.checkInterval)
        }
    }

    /// Deduplicates identical failure logs by `logKey` until a subsequent check succeeds.
    private func logFailureOnce(_ error: UpdateCheckError, trigger: CheckTrigger, elapsedMs: UInt64) {
        let key = error.logKey
        guard lastLoggedFailureKey != key else { return }
        lastLoggedFailureKey = key
        logger.error("Update check failed: operation=update-check trigger=\(trigger.rawValue, privacy: .public) reason=\(key, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public)")
    }

    /// Restores a cached update only if it still parses strictly and exceeds the running bundle version.
    private func restoreCachedUpdateIfNewer() {
        guard let currentVersion,
              let raw = preferences.string(forKey: Self.lastKnownVersionKey),
              let cached = ReleaseVersion(parsing: raw),
              cached > currentVersion
        else {
            preferences.removeObject(forKey: Self.lastKnownVersionKey)
            if case .updateAvailable = availability {
                availability = .unknown
            }
            return
        }
        availability = .updateAvailable(version: cached, installSource: resolvedInstallSource)
    }

    private func scheduleLazyInstallSourceResolution() {
        guard resolvedInstallSource == nil, installSourceTask == nil else { return }
        _ = startInstallSourceTask()
    }

    private func resolveInstallSourceIfNeeded() async -> InstallSource {
        if let resolvedInstallSource {
            return resolvedInstallSource
        }
        let task = installSourceTask ?? startInstallSourceTask()
        return await task.value
    }

    /// Runs Caskroom detection off the main actor at `.utility` priority and updates pending UI state.
    private func startInstallSourceTask() -> Task<InstallSource, Never> {
        let detect = detectInstallSource
        let task = Task<InstallSource, Never> { [weak self] in
            let detected = await Task.detached(priority: .utility) { detect() }.value
            guard let self, !isStopped, !Task.isCancelled else { return detected }
            resolvedInstallSource = detected
            installSourceTask = nil
            if case let .updateAvailable(version, nil) = availability {
                availability = .updateAvailable(version: version, installSource: detected)
                publishState()
            }
            return detected
        }
        installSourceTask = task
        return task
    }

    /// Invalidates timers, observers, and tasks in one place for both `stop()` and `isolated deinit`.
    private func tearDownAllBackgroundWork() {
        checkGeneration &+= 1
        timer?.invalidate()
        timer = nil
        removeWakeObserver()
        inFlightTask?.cancel()
        inFlightTask = nil
        inFlightTrigger = nil
        installSourceTask?.cancel()
        installSourceTask = nil
    }

    private func publishState() {
        onStateChange?(currentState)
    }
}
