// Isolated runtime loader and device lifecycle manager for Apple's private MultitouchSupport framework.
//
// This is the ONLY file in SweetMX that references `MultitouchSupport.framework`, and it loads the
// library exclusively through `dlopen` / `dlsym` (never linked in `Package.swift`). If the framework
// or any required symbol disappears in a future macOS release, gestures turn off cleanly, SweetMX
// logs one warning, and every keyboard binding continues unaffected.

import CoreFoundation
import Darwin
import Foundation
import OSLog
import Synchronization
import WMCore

/// Dynamic library path and C symbol names resolved from `MultitouchSupport.framework`.
///
/// Injectable so automated checks can rename any symbol or supply a missing path to prove the
/// fail-closed fallback without modifying production binaries.
public struct TouchFrameworkSpec: Equatable, Sendable {
    public static let system = TouchFrameworkSpec()

    public let frameworkPath: String
    public let createListSymbol: String
    public let registerCallbackSymbol: String
    public let unregisterCallbackSymbol: String
    public let startDeviceSymbol: String
    public let stopDeviceSymbol: String

    public init(
        frameworkPath: String = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport",
        createListSymbol: String = "MTDeviceCreateList",
        registerCallbackSymbol: String = "MTRegisterContactFrameCallback",
        unregisterCallbackSymbol: String = "MTUnregisterContactFrameCallback",
        startDeviceSymbol: String = "MTDeviceStart",
        stopDeviceSymbol: String = "MTDeviceStop"
    ) {
        self.frameworkPath = frameworkPath
        self.createListSymbol = createListSymbol
        self.registerCallbackSymbol = registerCallbackSymbol
        self.unregisterCallbackSymbol = unregisterCallbackSymbol
        self.startDeviceSymbol = startDeviceSymbol
        self.stopDeviceSymbol = stopDeviceSymbol
    }
}

/// Routes the C callback (which carries no `refcon`) to the single active live `TouchMonitor`.
private enum ActiveTouchHub {
    private struct Slot: @unchecked Sendable {
        let id: ObjectIdentifier
        weak var monitor: TouchMonitor?
    }

    private static let current = Mutex<Slot?>(nil)

    static func activate(_ monitor: TouchMonitor) {
        current.withLock { $0 = Slot(id: ObjectIdentifier(monitor), monitor: monitor) }
    }

    static func deactivate(_ monitor: TouchMonitor) {
        let id = ObjectIdentifier(monitor)
        current.withLock { slot in
            if slot?.id == id {
                slot = nil
            }
        }
    }

    static func deliver(_ frame: TouchFrame, deviceKey: UInt) {
        let target = current.withLock { $0?.monitor }
        target?.processFrame(frame, deviceKey: deviceKey)
    }
}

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
        case stopped
        case active(deviceCount: Int)
        case noDevices
        case unavailable(String)

        public var isActive: Bool {
            if case .active = self {
                return true
            }
            return false
        }

        public var unavailableReason: String? {
            if case let .unavailable(reason) = self {
                return reason
            }
            return nil
        }

        public var summaryText: String {
            switch self {
            case .stopped: "stopped"
            case let .active(count): "active (\(count) device\(count == 1 ? "" : "s"))"
            case .noDevices: "no multitouch device"
            case let .unavailable(reason): "unavailable: \(reason)"
            }
        }
    }

    /// Byte layout of one `MTTouch` record in `MultitouchSupport`'s contact callback buffer.
    ///
    /// Verified on real MacBook hardware in the S1 spike (`spikes/wm-s1-asg-1494`).
    private enum FingerLayout {
        static let stride = 96
        static let identifierOffset = 16
        static let stateOffset = 20
        static let normalizedXOffset = 32
        static let normalizedYOffset = 36
    }

    private enum Timing {
        /// Drain window between `MTUnregisterContactFrameCallback` and `MTDeviceStop` so any
        /// in-flight callback on Apple's internal multitouch thread finishes before release.
        static let stopDrainMicroseconds: useconds_t = 50000
        /// Delay after system wake before re-enumerating built-in and Bluetooth trackpads.
        static let wakeRestartDelay: DispatchTimeInterval = .milliseconds(750)
    }

    private enum RunState: Sendable {
        case stopped
        case running
        case pausedForSleep
    }

    private enum DetachMode {
        case stop
        case exit
        case sleep
        case deinitCleanup
    }

    private enum LoadResult {
        case loaded(LoadedFunctions)
        case failed(String)

        var functions: LoadedFunctions? {
            if case let .loaded(fns) = self {
                return fns
            }
            return nil
        }
    }

    private struct MissingSymbolError: Error {
        let name: String
    }

    private typealias CreateListFn = @convention(c) () -> Unmanaged<CFArray>?
    private typealias ContactCallbackFn = @convention(c) (
        UnsafeRawPointer?,
        UnsafeRawPointer?,
        Int32,
        Double,
        Int32
    ) -> Int32
    private typealias RegisterCallbackFn = @convention(c) (UnsafeRawPointer, ContactCallbackFn) -> Void
    private typealias UnregisterCallbackFn = @convention(c) (UnsafeRawPointer, ContactCallbackFn) -> Void
    private typealias StartDeviceFn = @convention(c) (UnsafeRawPointer, Int32) -> Int32
    private typealias StopDeviceFn = @convention(c) (UnsafeRawPointer) -> Int32

    /// Resolved private framework entry points. The winning `dlopen` handle intentionally stays
    /// open for the process lifetime because unloading a system framework with internal IOKit
    /// threads is unsafe; failed loads and losing concurrent loads close their handles immediately.
    private struct LoadedFunctions: @unchecked Sendable {
        let createList: CreateListFn
        let registerCallback: RegisterCallbackFn
        let unregisterCallback: UnregisterCallbackFn
        let startDevice: StartDeviceFn
        let stopDevice: StopDeviceFn
    }

    private struct MonitorState: Sendable {
        var recognizers: [UInt: GestureRecognizer] = [:]
        var runState: RunState = .stopped
        var status: Status = .stopped
        var generation: UInt64 = 0
        var hasLoggedWarning = false
        var loadResult: LoadResult?
        var onGesture: (@Sendable (TrackpadGesture, UInt64) -> Void)?
        var onStatusChange: (@Sendable (Status) -> Void)?
        var onWarning: (@Sendable (String) -> Void)?
    }

    /// Holds live `CFArray` handles and started device indices owned exclusively by `lifecycleQueue`.
    private final class HardwareSession: @unchecked Sendable {
        var deviceList: CFArray?
        var startedIndices: [CFIndex] = []
    }

    /// Static C callback registered with `MTRegisterContactFrameCallback`.
    private static let contactCallback: ContactCallbackFn = { device, buffer, count, timestamp, _ in
        let deviceKey = device.map { UInt(bitPattern: $0) } ?? 0
        if count == 0 {
            ActiveTouchHub.deliver(TouchFrame(t: timestamp, fingers: []), deviceKey: deviceKey)
            return 0
        }
        // Fail closed on negative counts, oversized counts, or a nil buffer with positive count
        // rather than dereferencing out of bounds or fabricating a synthetic lift frame.
        guard count > 0,
              Int(count) <= GestureRecognizer.Threshold.maximumContactsPerFrame,
              let buffer
        else {
            return 0
        }
        let contactCount = Int(count)
        var fingers: [TouchFinger] = []
        fingers.reserveCapacity(contactCount)
        for slot in 0 ..< contactCount {
            let record = buffer + slot * FingerLayout.stride
            fingers.append(TouchFinger(
                id: record.loadUnaligned(fromByteOffset: FingerLayout.identifierOffset, as: Int32.self),
                state: record.loadUnaligned(fromByteOffset: FingerLayout.stateOffset, as: Int32.self),
                x: record.loadUnaligned(fromByteOffset: FingerLayout.normalizedXOffset, as: Float.self),
                y: record.loadUnaligned(fromByteOffset: FingerLayout.normalizedYOffset, as: Float.self)
            ))
        }
        ActiveTouchHub.deliver(TouchFrame(t: timestamp, fingers: fingers), deviceKey: deviceKey)
        return 0
    }

    private static let logCategory = "wm-touch"
    private static let lifecycleQueue = DispatchQueue(label: "com.sagmans.sweetmx.touch-lifecycle", qos: .userInteractive)

    private let spec: TouchFrameworkSpec
    private let logger: Logger
    private let state = Mutex(MonitorState())
    private let hardware = HardwareSession()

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

    public init(spec: TouchFrameworkSpec = .system, logSubsystem: String) {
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
    @discardableResult
    public func start() -> Status {
        let loaded: LoadedFunctions
        switch ensureLoaded() {
        case let .loaded(functions):
            loaded = functions
        case let .failed(reason):
            return recordUnavailable(reason)
        }

        let generation = state.withLock { current -> UInt64 in
            current.generation &+= 1
            current.recognizers.removeAll()
            current.runState = .running
            return current.generation
        }
        Self.lifecycleQueue.async { [weak self] in
            self?.attachIfCurrent(generation: generation, functions: loaded)
        }
        return status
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
        let context = state.withLock { current -> (UInt64, LoadedFunctions)? in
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

    // MARK: - Dynamic Loading (Single Isolated Entry Point)

    private func ensureLoaded() -> LoadResult {
        if let cached = state.withLock({ $0.loadResult }) {
            return cached
        }
        let (result, openedHandle) = Self.loadFramework(spec: spec)
        let (winner, shouldCloseDuplicate) = state.withLock { current -> (LoadResult, Bool) in
            if let cached = current.loadResult {
                return (cached, openedHandle != nil)
            }
            current.loadResult = result
            return (result, false)
        }
        if shouldCloseDuplicate, let openedHandle {
            dlclose(openedHandle)
        }
        return winner
    }

    private static func loadFramework(spec: TouchFrameworkSpec) -> (LoadResult, UnsafeMutableRawPointer?) {
        guard let handle = dlopen(spec.frameworkPath, RTLD_NOW | RTLD_LOCAL) else {
            let detail = dlerror().map { String(cString: $0) } ?? "dlopen returned nil"
            return (.failed("cannot load MultitouchSupport (\(detail))"), nil)
        }
        do {
            let functions = try LoadedFunctions(
                createList: resolveSymbol(handle, spec.createListSymbol, as: CreateListFn.self),
                registerCallback: resolveSymbol(handle, spec.registerCallbackSymbol, as: RegisterCallbackFn.self),
                unregisterCallback: resolveSymbol(handle, spec.unregisterCallbackSymbol, as: UnregisterCallbackFn.self),
                startDevice: resolveSymbol(handle, spec.startDeviceSymbol, as: StartDeviceFn.self),
                stopDevice: resolveSymbol(handle, spec.stopDeviceSymbol, as: StopDeviceFn.self)
            )
            return (.loaded(functions), handle)
        } catch let error as MissingSymbolError {
            // Safe to close here: no callback was registered and no device was started.
            dlclose(handle)
            return (.failed("missing MultitouchSupport symbol '\(error.name)'"), nil)
        } catch {
            dlclose(handle)
            return (.failed("cannot resolve MultitouchSupport symbols"), nil)
        }
    }

    private static func resolveSymbol<T>(_ handle: UnsafeMutableRawPointer, _ name: String, as _: T.Type) throws -> T {
        guard let address = dlsym(handle, name) else {
            throw MissingSymbolError(name: name)
        }
        return unsafeBitCast(address, to: T.self)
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
        ActiveTouchHub.deactivate(self)
        let (functions, statusObserver) = state.withLock { current -> (LoadedFunctions?, (@Sendable (Status) -> Void)?) in
            if mode == .sleep, current.runState != .running {
                return (nil, nil)
            }
            current.generation &+= 1
            current.recognizers.removeAll()
            current.runState = mode == .sleep ? .pausedForSleep : .stopped
            let notifyStopped: Bool
            if mode == .stop || mode == .exit {
                notifyStopped = current.status != .stopped && mode == .stop
                current.status = .stopped
            } else {
                notifyStopped = false
            }
            return (current.loadResult?.functions, notifyStopped ? current.onStatusChange : nil)
        }
        statusObserver?(.stopped)
        guard let functions else { return }

        let session = hardware
        switch mode {
        case .stop, .deinitCleanup:
            Self.lifecycleQueue.async {
                Self.detachDevices(session: session, functions: functions)
            }
        case .exit, .sleep:
            Self.lifecycleQueue.sync {
                Self.detachDevices(session: session, functions: functions)
            }
        }
    }

    private func attachIfCurrent(generation: UInt64, functions: LoadedFunctions) {
        let isCurrent = state.withLock { $0.generation == generation && $0.runState == .running }
        guard isCurrent else { return }

        Self.detachDevices(session: hardware, functions: functions)

        guard let list = functions.createList()?.takeRetainedValue() else {
            publishStatus(.noDevices, generation: generation)
            return
        }
        let total = CFArrayGetCount(list)
        guard total > 0 else {
            publishStatus(.noDevices, generation: generation)
            return
        }

        // Activate hub only right before registering live callbacks so sleep/wake delays never
        // route frames from stale pre-sleep handles.
        ActiveTouchHub.activate(self)
        var startedIndices: [CFIndex] = []
        startedIndices.reserveCapacity(total)
        for index in 0 ..< total {
            guard let device = CFArrayGetValueAtIndex(list, index) else { continue }
            functions.registerCallback(device, Self.contactCallback)
            if functions.startDevice(device, 0) == 0 {
                startedIndices.append(index)
            } else {
                functions.unregisterCallback(device, Self.contactCallback)
            }
        }
        guard !startedIndices.isEmpty else {
            ActiveTouchHub.deactivate(self)
            publishStatus(.noDevices, generation: generation)
            return
        }
        hardware.deviceList = list
        hardware.startedIndices = startedIndices
        logger.info("Trackpad gestures started: devices=\(startedIndices.count, privacy: .public)")
        publishStatus(.active(deviceCount: startedIndices.count), generation: generation)
    }

    private func publishStatus(_ newStatus: Status, generation: UInt64) {
        let observer = state.withLock { current -> (@Sendable (Status) -> Void)? in
            guard current.generation == generation else { return nil }
            let changed = current.status != newStatus
            current.status = newStatus
            return changed ? current.onStatusChange : nil
        }
        observer?(newStatus)
    }

    private static func detachDevices(session: HardwareSession, functions: LoadedFunctions) {
        guard let list = session.deviceList else { return }
        let indices = session.startedIndices
        for index in indices {
            guard let device = CFArrayGetValueAtIndex(list, index) else { continue }
            functions.unregisterCallback(device, contactCallback)
        }
        if !indices.isEmpty {
            usleep(Timing.stopDrainMicroseconds)
        }
        for index in indices {
            guard let device = CFArrayGetValueAtIndex(list, index) else { continue }
            _ = functions.stopDevice(device)
        }
        session.deviceList = nil
        session.startedIndices = []
    }
}
