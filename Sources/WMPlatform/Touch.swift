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

    static func deliver(_ frame: TouchFrame) {
        let target = current.withLock { $0?.monitor }
        target?.processFrame(frame)
    }
}

/// Streams raw multitouch frames into `WMCore.GestureRecognizer` and emits recognized gestures.
///
/// All `MultitouchSupport` device start/stop operations are serialized on a private background
/// queue with a drain window between unregistering callbacks and stopping devices, avoiding the
/// framework's background-thread teardown race across stop, sleep, and wake cycles.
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

    private enum LoadResult {
        case loaded(LoadedFunctions)
        case failed(String)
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

    private struct LoadedFunctions: @unchecked Sendable {
        let handle: UnsafeMutableRawPointer
        let createList: CreateListFn
        let registerCallback: RegisterCallbackFn
        let unregisterCallback: UnregisterCallbackFn
        let startDevice: StartDeviceFn
        let stopDevice: StopDeviceFn
    }

    private struct RecognizerState: Sendable {
        var recognizer = GestureRecognizer()
        var isAcceptingFrames = false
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
    private static let contactCallback: ContactCallbackFn = { _, buffer, count, timestamp, _ in
        let safeCount = min(max(Int(count), 0), GestureRecognizer.Threshold.maximumContactsPerFrame)
        var fingers: [TouchFinger] = []
        if let buffer, safeCount > 0 {
            fingers.reserveCapacity(safeCount)
            for slot in 0 ..< safeCount {
                let record = buffer + slot * FingerLayout.stride
                fingers.append(TouchFinger(
                    id: record.loadUnaligned(fromByteOffset: FingerLayout.identifierOffset, as: Int32.self),
                    state: record.loadUnaligned(fromByteOffset: FingerLayout.stateOffset, as: Int32.self),
                    x: record.loadUnaligned(fromByteOffset: FingerLayout.normalizedXOffset, as: Float.self),
                    y: record.loadUnaligned(fromByteOffset: FingerLayout.normalizedYOffset, as: Float.self)
                ))
            }
        }
        ActiveTouchHub.deliver(TouchFrame(t: timestamp, fingers: fingers))
        return 0
    }

    private static let logCategory = "wm-touch"
    private static let lifecycleQueue = DispatchQueue(label: "com.sagmans.sweetmx.touch-lifecycle", qos: .userInteractive)

    private let spec: TouchFrameworkSpec
    private let logger: Logger
    private let state = Mutex(RecognizerState())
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

    /// Optional observer invoked once when the private framework or any symbol fails to load.
    public var onWarning: (@Sendable (String) -> Void)? {
        get { state.withLock { $0.onWarning } }
        set { state.withLock { $0.onWarning = newValue } }
    }

    public init(spec: TouchFrameworkSpec = .system, logSubsystem: String) {
        self.spec = spec
        logger = Logger(subsystem: logSubsystem, category: Self.logCategory)
    }

    deinit {
        ActiveTouchHub.deactivate(self)
        let functions = state.withLock { current -> LoadedFunctions? in
            current.isAcceptingFrames = false
            current.recognizer.reset()
            current.generation &+= 1
            if case let .loaded(loaded) = current.loadResult {
                return loaded
            }
            return nil
        }
        if let functions {
            let session = hardware
            Self.lifecycleQueue.async {
                Self.detachDevices(session: session, functions: functions, drain: true)
            }
        }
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
            current.recognizer.reset()
            current.isAcceptingFrames = true
            return current.generation
        }
        ActiveTouchHub.activate(self)
        scheduleAttach(generation: generation, functions: loaded)
        return status
    }

    /// Immediately stops gesture dispatch and tears down hardware callbacks off the calling thread.
    public func stop() {
        ActiveTouchHub.deactivate(self)
        let (functions, callback) = state.withLock { current -> (LoadedFunctions?, (@Sendable (Status) -> Void)?) in
            current.generation &+= 1
            current.isAcceptingFrames = false
            current.recognizer.reset()
            let changed = current.status != .stopped
            current.status = .stopped
            let loaded: LoadedFunctions? = if case let .loaded(fns) = current.loadResult {
                fns
            } else {
                nil
            }
            return (loaded, changed ? current.onStatusChange : nil)
        }
        callback?(.stopped)
        if let functions {
            let session = hardware
            Self.lifecycleQueue.async {
                Self.detachDevices(session: session, functions: functions, drain: true)
            }
        }
    }

    /// Stops hardware callbacks synchronously without sleeping when the process is terminating.
    public func stopForExit() {
        ActiveTouchHub.deactivate(self)
        let functions = state.withLock { current -> LoadedFunctions? in
            current.generation &+= 1
            current.isAcceptingFrames = false
            current.recognizer.reset()
            current.status = .stopped
            if case let .loaded(fns) = current.loadResult {
                return fns
            }
            return nil
        }
        if let functions {
            let session = hardware
            Self.lifecycleQueue.sync {
                Self.detachDevices(session: session, functions: functions, drain: false)
            }
        }
    }

    /// Tears down multitouch handles cleanly before macOS sleeps so wake never touches stale refs.
    public func pauseForSleep() {
        ActiveTouchHub.deactivate(self)
        let functions = state.withLock { current -> LoadedFunctions? in
            guard current.isAcceptingFrames else { return nil }
            current.generation &+= 1
            current.recognizer.reset()
            if case let .loaded(fns) = current.loadResult {
                return fns
            }
            return nil
        }
        if let functions {
            let session = hardware
            Self.lifecycleQueue.async {
                Self.detachDevices(session: session, functions: functions, drain: true)
            }
        }
    }

    /// Re-enumerates built-in and Bluetooth trackpads after macOS wakes, if monitoring is still active.
    public func resumeAfterWake() {
        let context = state.withLock { current -> (UInt64, LoadedFunctions)? in
            guard current.isAcceptingFrames, case let .loaded(fns) = current.loadResult else { return nil }
            current.generation &+= 1
            current.recognizer.reset()
            return (current.generation, fns)
        }
        guard let (generation, functions) = context else { return }
        ActiveTouchHub.activate(self)
        Self.lifecycleQueue.asyncAfter(deadline: .now() + Timing.wakeRestartDelay) { [weak self] in
            self?.attachIfCurrent(generation: generation, functions: functions)
        }
    }

    /// Clears any half-completed placement (used across display sleep/wake without tearing down devices).
    public func resetRecognizer() {
        state.withLock { $0.recognizer.reset() }
    }

    /// Feeds one `TouchFrame` directly through this monitor's recognizer and callback pipeline.
    ///
    /// Used both by the live C callback and by automated latency benchmarks / tests without hardware.
    public func processFrame(_ frame: TouchFrame) {
        let match = state.withLock { current -> (TrackpadGesture, @Sendable (TrackpadGesture, UInt64) -> Void)? in
            guard current.isAcceptingFrames, let gesture = current.recognizer.feed(frame), let handler = current.onGesture else {
                return nil
            }
            return (gesture, handler)
        }
        if let (gesture, handler) = match {
            handler(gesture, clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
        }
    }

    /// Enables frame processing for offline benchmark/test injection without loading the framework.
    public func enableSyntheticDelivery() {
        state.withLock { current in
            current.recognizer.reset()
            current.isAcceptingFrames = true
        }
    }

    // MARK: - Dynamic Loading (Single Isolated Entry Point)

    private func ensureLoaded() -> LoadResult {
        if let cached = state.withLock({ $0.loadResult }) {
            return cached
        }
        let result = Self.loadFramework(spec: spec)
        return state.withLock { current in
            if let cached = current.loadResult {
                return cached
            }
            current.loadResult = result
            return result
        }
    }

    private static func loadFramework(spec: TouchFrameworkSpec) -> LoadResult {
        guard let handle = dlopen(spec.frameworkPath, RTLD_NOW | RTLD_LOCAL) else {
            let detail = dlerror().map { String(cString: $0) } ?? "dlopen returned nil"
            return .failed("cannot load MultitouchSupport (\(detail))")
        }
        guard let createList = resolveSymbol(handle, spec.createListSymbol, as: CreateListFn.self),
              let registerCallback = resolveSymbol(handle, spec.registerCallbackSymbol, as: RegisterCallbackFn.self),
              let unregisterCallback = resolveSymbol(handle, spec.unregisterCallbackSymbol, as: UnregisterCallbackFn.self),
              let startDevice = resolveSymbol(handle, spec.startDeviceSymbol, as: StartDeviceFn.self),
              let stopDevice = resolveSymbol(handle, spec.stopDeviceSymbol, as: StopDeviceFn.self)
        else {
            let missing = firstMissingSymbol(handle: handle, spec: spec)
            // Safe to close here: no callback was registered and no device was started.
            dlclose(handle)
            return .failed("missing MultitouchSupport symbol '\(missing)'")
        }
        return .loaded(LoadedFunctions(
            handle: handle,
            createList: createList,
            registerCallback: registerCallback,
            unregisterCallback: unregisterCallback,
            startDevice: startDevice,
            stopDevice: stopDevice
        ))
    }

    private static func resolveSymbol<T>(_ handle: UnsafeMutableRawPointer, _ name: String, as _: T.Type) -> T? {
        guard let address = dlsym(handle, name) else { return nil }
        return unsafeBitCast(address, to: T.self)
    }

    private static func firstMissingSymbol(handle: UnsafeMutableRawPointer, spec: TouchFrameworkSpec) -> String {
        let names = [
            spec.createListSymbol,
            spec.registerCallbackSymbol,
            spec.unregisterCallbackSymbol,
            spec.startDeviceSymbol,
            spec.stopDeviceSymbol,
        ]
        return names.first { dlsym(handle, $0) == nil } ?? "unknown"
    }

    private func recordUnavailable(_ reason: String) -> Status {
        let newStatus = Status.unavailable(reason)
        let (shouldWarn, warningObserver, statusObserver) = state.withLock { current -> (Bool, (@Sendable (String) -> Void)?, (@Sendable (Status) -> Void)?) in
            let warn = !current.hasLoggedWarning
            current.hasLoggedWarning = true
            let changed = current.status != newStatus
            current.status = newStatus
            current.isAcceptingFrames = false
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

    private func scheduleAttach(generation: UInt64, functions: LoadedFunctions) {
        Self.lifecycleQueue.async { [weak self] in
            self?.attachIfCurrent(generation: generation, functions: functions)
        }
    }

    private func attachIfCurrent(generation: UInt64, functions: LoadedFunctions) {
        let isCurrent = state.withLock { $0.generation == generation && $0.isAcceptingFrames }
        guard isCurrent else { return }

        Self.detachDevices(session: hardware, functions: functions, drain: true)

        guard let list = functions.createList()?.takeRetainedValue() else {
            publishStatus(.noDevices, generation: generation)
            return
        }
        let total = CFArrayGetCount(list)
        guard total > 0 else {
            publishStatus(.noDevices, generation: generation)
            return
        }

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

    private static func detachDevices(session: HardwareSession, functions: LoadedFunctions, drain: Bool) {
        guard let list = session.deviceList else { return }
        let indices = session.startedIndices
        for index in indices {
            guard let device = CFArrayGetValueAtIndex(list, index) else { continue }
            functions.unregisterCallback(device, contactCallback)
        }
        if drain, !indices.isEmpty {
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
