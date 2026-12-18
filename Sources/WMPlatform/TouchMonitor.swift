// Memory-safe multitouch lifecycle monitor, status reporter, and per-device gesture dispatcher.
//
// All dynamic loading, raw pointer decoding, and `MTDevice*` C-ABI calls stay isolated inside
// `Touch.swift` (`MultitouchBridge`) so this file remains 100% pointer-free Swift.

import Darwin
import Dispatch
import OSLog
import Synchronization
import WMCore

/// Streams raw multitouch frames into per-device `WMCore.GestureRecognizer` instances and emits
/// recognized gestures.
///
/// Each connected multitouch surface (built-in trackpad, external Magic Trackpad, Magic Mouse) gets
/// its own recognizer keyed by `MTDeviceRef` address so resting a finger on one surface can never
/// break baselines or reset the single-placement latch on another. All device start/stop calls are
/// serialized on a private background queue with a drain window between unregistering callbacks and
/// stopping devices to prevent teardown crashes across stop, quit, sleep, and wake cycles.
public final class TouchMonitor: Sendable {
    /// Current runtime state of trackpad gesture monitoring.
    public enum Status: Equatable, Sendable {
        /// Monitoring is inactive after explicit stop, sleep teardown, or before initial start.
        case stopped
        /// Streaming contact frames from `deviceCount` started multitouch surfaces.
        case active(deviceCount: Int)
        /// Framework loaded cleanly, but no multitouch hardware was attached or started.
        case noDevices
        /// Private framework or a required symbol failed to load; gestures remain disabled.
        case unavailable(String)

        /// True only when at least one multitouch surface is actively streaming.
        public var isActive: Bool {
            if case .active = self {
                return true
            }
            return false
        }

        /// Load-failure explanation when `status` is `.unavailable`, or `nil` otherwise.
        public var unavailableReason: String? {
            if case let .unavailable(reason) = self {
                return reason
            }
            return nil
        }

        /// Concise status text for diagnostics and UI display.
        public var summaryText: String {
            switch self {
            case .stopped: "stopped"
            case let .active(count): "active (\(count) device\(count == 1 ? "" : "s"))"
            case .noDevices: "no multitouch device"
            case let .unavailable(reason): "unavailable: \(reason)"
            }
        }
    }

    private enum Timing {
        /// Delay after system wake before re-enumerating built-in and Bluetooth trackpads.
        static let wakeRestartDelay: DispatchTimeInterval = .milliseconds(750)
    }

    /// Distinguishes sleep pause from explicit stop so wake never restarts a stopped monitor.
    private enum RunState: Sendable {
        case stopped
        case running
        case pausedForSleep
    }

    /// Encodes lifecycle teardown differences across stop, process exit, sleep, and `deinit`.
    private enum DetachMode {
        case stop
        case exit
        case sleep
        case deinitCleanup

        /// Only pause active monitoring for sleep; leave an already-stopped monitor stopped.
        var requiresRunningState: Bool {
            self == .sleep
        }

        var targetRunState: RunState {
            self == .sleep ? .pausedForSleep : .stopped
        }

        /// Keeps `.sleep` and `deinit` from overwriting status mid-suspend or during teardown.
        var resetsStatusToStopped: Bool {
            self == .stop || self == .exit
        }

        /// Suppresses status callbacks on exit so shutdown observers do not trigger UI updates.
        var notifiesStatusChange: Bool {
            self == .stop
        }

        /// Exit and sleep must finish draining callbacks before returning; normal stop stays non-blocking.
        var isSynchronous: Bool {
            self == .exit || self == .sleep
        }
    }

    private struct MonitorState: Sendable {
        var recognizers: [UInt: GestureRecognizer] = [:]
        var runState: RunState = .stopped
        var status: Status = .stopped
        /// Fences stale async attach and status updates across rapid start/stop/sleep cycles.
        var generation: UInt64 = 0
        /// Limits unavailable-framework warnings to once per monitor lifetime.
        var hasLoggedWarning = false
        var loadResult: MultitouchBridge.LoadResult?
        var onGesture: (@Sendable (TrackpadGesture, UInt64) -> Void)?
        var onStatusChange: (@Sendable (Status) -> Void)?
        var onWarning: (@Sendable (String) -> Void)?
    }

    private static let logCategory = "wm-touch"
    /// Process-wide serial queue because `MultitouchSupport` hardware lifecycle is global state.
    private static let lifecycleQueue = DispatchQueue(label: "com.sagmans.sweetmx.touch-lifecycle", qos: .userInteractive)

    private let spec: TouchFrameworkSpec
    private let logger: Logger
    private let state = Mutex(MonitorState())
    private let hardware = MultitouchBridge.HardwareSession()

    public var status: Status {
        state.withLock { $0.status }
    }

    /// Called on the multitouch callback thread immediately when a gesture crosses its threshold,
    /// carrying the monotonic uptime timestamp (`CLOCK_UPTIME_RAW` nanoseconds) of recognition.
    public var onGesture: (@Sendable (TrackpadGesture, UInt64) -> Void)? {
        get { state.withLock { $0.onGesture } }
        set { state.withLock { $0.onGesture = newValue } }
    }

    /// Called whenever `status` changes (may run on a background queue).
    public var onStatusChange: (@Sendable (Status) -> Void)? {
        get { state.withLock { $0.onStatusChange } }
        set { state.withLock { $0.onStatusChange = newValue } }
    }

    /// Internal test observer invoked once when the private framework or any symbol fails to load.
    var onWarning: (@Sendable (String) -> Void)? {
        get { state.withLock { $0.onWarning } }
        set { state.withLock { $0.onWarning = newValue } }
    }

    public convenience init(logSubsystem: String) {
        self.init(spec: .system, logSubsystem: logSubsystem)
    }

    init(spec: TouchFrameworkSpec, logSubsystem: String) {
        self.spec = spec
        logger = Logger(subsystem: logSubsystem, category: Self.logCategory)
    }

    deinit {
        detach(.deinitCleanup)
    }

    /// Loads `MultitouchSupport.framework` (once) and starts streaming from all multitouch devices.
    ///
    /// Fails closed when the framework or any required symbol is missing: logs one warning, sets
    /// `status` to `.unavailable`, and returns `.unavailable` synchronously without crashing.
    /// When loaded, hardware attachment runs asynchronously and this returns the prior `status`
    /// until `onStatusChange` publishes the new state.
    @discardableResult
    public func start() -> Status {
        let loaded: MultitouchBridge.LoadedFunctions
        switch ensureLoaded() {
        case let .loaded(functions):
            loaded = functions
        case let .failed(reason):
            return recordUnavailable(reason)
        }

        let (generation, currentStatus) = state.withLock { current -> (UInt64, Status) in
            current.generation &+= 1
            current.recognizers.removeAll()
            current.runState = .running
            return (current.generation, current.status)
        }
        Self.lifecycleQueue.async { [weak self] in
            self?.attachIfCurrent(generation: generation, functions: loaded)
        }
        return currentStatus
    }

    /// Immediately stops gesture dispatch and tears down hardware callbacks off the calling thread.
    public func stop() {
        detach(.stop)
    }

    /// Stops hardware callbacks synchronously (including callback drain) before process exit.
    public func stopForExit() {
        detach(.exit)
    }

    /// Tears down multitouch handles synchronously before macOS sleeps so stale handles never
    /// survive system suspend.
    public func pauseForSleep() {
        detach(.sleep)
    }

    /// Re-enumerates built-in and Bluetooth trackpads after macOS wakes, if paused for sleep.
    public func resumeAfterWake() {
        let context = state.withLock { current -> (UInt64, MultitouchBridge.LoadedFunctions)? in
            guard current.runState == .pausedForSleep, let fns = current.loadResult?.functions else { return nil }
            current.generation &+= 1
            current.recognizers.removeAll()
            current.runState = .running
            return (current.generation, fns)
        }
        guard let (generation, functions) = context else { return }
        Self.lifecycleQueue.asyncAfter(deadline: .now() + Timing.wakeRestartDelay) { [weak self] in
            self?.attachIfCurrent(generation: generation, functions: functions)
        }
    }

    /// Clears any half-completed placement (used across display sleep/wake without tearing down devices).
    public func resetRecognizer() {
        state.withLock { $0.recognizers.removeAll() }
    }

    /// Feeds one `TouchFrame` for `deviceKey` through its isolated recognizer and callback pipeline.
    func processFrame(_ frame: TouchFrame, deviceKey: UInt = 0) {
        let match = state.withLock { current -> (TrackpadGesture, @Sendable (TrackpadGesture, UInt64) -> Void)? in
            guard current.runState == .running else { return nil }
            var recognizer = current.recognizers[deviceKey] ?? GestureRecognizer()
            let gesture = recognizer.feed(frame)
            // Drop idle recognizers so disconnected or transient device keys do not accumulate.
            current.recognizers[deviceKey] = recognizer.isIdle ? nil : recognizer
            guard let gesture, let handler = current.onGesture else { return nil }
            return (gesture, handler)
        }
        if let (gesture, handler) = match {
            handler(gesture, clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
        }
    }

    /// Enables offline frame injection for tests and benchmarks without loading the private framework.
    func enableSyntheticDelivery() {
        state.withLock { current in
            current.recognizers.removeAll()
            current.runState = .running
        }
    }

    // MARK: - One-Time Load Caching & Status Reporting

    private func ensureLoaded() -> MultitouchBridge.LoadResult {
        if let cached = state.withLock({ $0.loadResult }) {
            return cached
        }
        let attempt = MultitouchBridge.loadFramework(spec: spec)
        let (winner, shouldCloseDuplicate) = state.withLock { current -> (MultitouchBridge.LoadResult, Bool) in
            if let cached = current.loadResult {
                return (cached, true)
            }
            current.loadResult = attempt.result
            return (attempt.result, false)
        }
        if shouldCloseDuplicate {
            attempt.closeIfUnused()
        }
        return winner
    }

    private func recordUnavailable(_ reason: String) -> Status {
        let newStatus = Status.unavailable(reason)
        let (shouldWarn, warningObserver, statusObserver) = state.withLock { current -> (Bool, (@Sendable (String) -> Void)?, (@Sendable (Status) -> Void)?) in
            let warn = !current.hasLoggedWarning
            current.hasLoggedWarning = true
            let changed = current.status != newStatus
            current.status = newStatus
            current.runState = .stopped
            return (warn, warn ? current.onWarning : nil, changed ? current.onStatusChange : nil)
        }
        if shouldWarn {
            logger.warning("Trackpad gestures disabled; keyboard shortcuts remain active: cause=\(reason, privacy: .public)")
            warningObserver?(reason)
        }
        statusObserver?(newStatus)
        return newStatus
    }

    // MARK: - Serialized Hardware Lifecycle

    private func detach(_ mode: DetachMode) {
        let outcome = state.withLock { current -> (proceed: Bool, functions: MultitouchBridge.LoadedFunctions?, observer: (@Sendable (Status) -> Void)?) in
            if mode.requiresRunningState, current.runState != .running {
                return (false, nil, nil)
            }
            current.generation &+= 1
            current.recognizers.removeAll()
            current.runState = mode.targetRunState
            let shouldNotify: Bool
            if mode.resetsStatusToStopped {
                shouldNotify = mode.notifiesStatusChange && current.status != .stopped
                current.status = .stopped
            } else {
                shouldNotify = false
            }
            return (true, current.loadResult?.functions, shouldNotify ? current.onStatusChange : nil)
        }
        guard outcome.proceed else { return }
        let monitorID = ObjectIdentifier(self)
        // Stop frame delivery synchronously before hardware teardown drains on `lifecycleQueue`.
        MultitouchBridge.deactivateHub(id: monitorID)
        outcome.observer?(.stopped)
        guard let functions = outcome.functions else { return }

        let session = hardware
        let teardown: @Sendable () -> Void = {
            MultitouchBridge.detachDevices(session: session, functions: functions, monitorID: monitorID)
        }
        if mode.isSynchronous {
            Self.lifecycleQueue.sync(execute: teardown)
        } else {
            Self.lifecycleQueue.async(execute: teardown)
        }
    }

    private func isCurrentSession(_ generation: UInt64) -> Bool {
        state.withLock { $0.generation == generation && $0.runState == .running }
    }

    private func attachIfCurrent(generation: UInt64, functions: MultitouchBridge.LoadedFunctions) {
        guard isCurrentSession(generation) else { return }

        let monitorID = ObjectIdentifier(self)
        let outcome = MultitouchBridge.attachDevices(
            session: hardware,
            functions: functions,
            monitorID: monitorID,
            isStillCurrent: { isCurrentSession(generation) },
            deliver: { [weak self] frame, deviceKey in
                self?.processFrame(frame, deviceKey: deviceKey)
            }
        )
        switch outcome {
        case .superseded:
            return
        case .noDevices:
            _ = publishStatus(.noDevices, generation: generation)
        case let .attached(deviceCount):
            guard publishStatus(.active(deviceCount: deviceCount), generation: generation) else {
                MultitouchBridge.detachDevices(session: hardware, functions: functions, monitorID: monitorID)
                return
            }
            logger.info("Trackpad gestures started: devices=\(deviceCount, privacy: .public)")
        }
    }

    private func publishStatus(_ newStatus: Status, generation: UInt64) -> Bool {
        let (isCurrent, observer) = state.withLock { current -> (Bool, (@Sendable (Status) -> Void)?) in
            guard current.generation == generation, current.runState == .running else { return (false, nil) }
            let changed = current.status != newStatus
            current.status = newStatus
            return (true, changed ? current.onStatusChange : nil)
        }
        observer?(newStatus)
        return isCurrent
    }
}
