// Isolated runtime loader and C-ABI device bridge for Apple's private MultitouchSupport framework.
//
// This is the ONLY file in SweetMX that references `MultitouchSupport.framework`, and it loads the
// library exclusively through `dlopen` / `dlsym` (never linked in `Package.swift`). Memory-safe
// monitor lifecycle, status publishing, and per-device gesture state live in `TouchMonitor.swift`.

import CoreFoundation
import Darwin
import Synchronization
import WMCore

/// Dynamic library path and C symbol names resolved from `MultitouchSupport.framework`.
///
/// Internal so only `WMPlatform` and `@testable` tests can substitute renamed symbols or missing
/// paths to prove the fail-closed fallback without exposing a `dlopen` injection seam to `SweetMX`.
struct TouchFrameworkSpec: Equatable, Sendable {
    static let system = TouchFrameworkSpec()

    let frameworkPath: String
    let createListSymbol: String
    let registerCallbackSymbol: String
    let unregisterCallbackSymbol: String
    let startDeviceSymbol: String
    let stopDeviceSymbol: String

    init(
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

/// Routes the C contact callback (which carries no `refcon`) to the single active live monitor
/// without coupling this C-ABI file back to `TouchMonitor`.
private enum ActiveTouchHub {
    private struct Slot: Sendable {
        let id: ObjectIdentifier
        let deliver: @Sendable (TouchFrame, UInt) -> Void
    }

    private static let current = Mutex<Slot?>(nil)

    static func activate(id: ObjectIdentifier, deliver: @escaping @Sendable (TouchFrame, UInt) -> Void) {
        current.withLock { $0 = Slot(id: id, deliver: deliver) }
    }

    static func deactivate(id: ObjectIdentifier) {
        // Match identity so an older monitor's delayed teardown never clears a newer active slot.
        current.withLock { slot in
            if slot?.id == id {
                slot = nil
            }
        }
    }

    static func deliver(_ frame: TouchFrame, deviceKey: UInt) {
        let handler = current.withLock { $0?.deliver }
        handler?(frame, deviceKey)
    }
}

/// Unsafe C-ABI sandbox for `MultitouchSupport.framework`: dynamic symbol resolution, `MTTouch`
/// contact decoding, device attach/detach, and the callback drain window before `MTDeviceStop`.
enum MultitouchBridge {
    /// Result of resolving all required private framework symbols.
    enum LoadResult: Sendable {
        case loaded(LoadedFunctions)
        case failed(String)

        /// Resolved function table when loading succeeded, or `nil` when gestures failed closed.
        var functions: LoadedFunctions? {
            if case let .loaded(fns) = self {
                return fns
            }
            return nil
        }
    }

    /// Outcome of one dynamic-load attempt paired with its raw handle so a losing concurrent load
    /// closes its duplicate handle inside this file without exposing raw pointers to callers.
    struct LoadAttempt {
        let result: LoadResult
        private let handle: UnsafeMutableRawPointer?

        init(result: LoadResult, handle: UnsafeMutableRawPointer?) {
            self.result = result
            self.handle = handle
        }

        /// Releases a redundant `dlopen` handle when another thread won the one-time load race.
        func closeIfUnused() {
            if let handle {
                dlclose(handle)
            }
        }
    }

    /// Result of enumerating and starting live multitouch hardware devices.
    enum AttachOutcome {
        /// Session generation changed mid-enumeration, so no device was started.
        case superseded
        /// No multitouch hardware was found or every device refused to start.
        case noDevices
        /// Number of hardware devices actively streaming contact frames.
        case attached(deviceCount: Int)
    }

    /// Holds live `CFArray` handles and started device indices owned exclusively by `TouchMonitor`'s
    /// serialized hardware lifecycle queue.
    final class HardwareSession: @unchecked Sendable {
        fileprivate var deviceList: CFArray?
        fileprivate var startedIndices: [CFIndex] = []
    }

    /// Resolved private framework entry points. The winning `dlopen` handle intentionally stays
    /// open for the process lifetime because unloading a system framework with internal IOKit
    /// threads is unsafe; failed loads and losing concurrent loads close their handles immediately.
    struct LoadedFunctions: @unchecked Sendable {
        fileprivate let createList: CreateListFn
        fileprivate let registerCallback: RegisterCallbackFn
        fileprivate let unregisterCallback: UnregisterCallbackFn
        fileprivate let startDevice: StartDeviceFn
        fileprivate let stopDevice: StopDeviceFn
    }

    /// Byte layout of one `MTTouch` record in `MultitouchSupport`'s contact callback buffer.
    ///
    /// Verified empirically on real MacBook hardware against the private framework's contact stream.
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
    }

    private struct MissingSymbolError: Error {
        let name: String
    }

    fileprivate typealias CreateListFn = @convention(c) () -> Unmanaged<CFArray>?
    fileprivate typealias ContactCallbackFn = @convention(c) (
        UnsafeRawPointer?,
        UnsafeRawPointer?,
        Int32,
        Double,
        Int32
    ) -> Int32
    fileprivate typealias RegisterCallbackFn = @convention(c) (UnsafeRawPointer, ContactCallbackFn) -> Void
    fileprivate typealias UnregisterCallbackFn = @convention(c) (UnsafeRawPointer, ContactCallbackFn) -> Void
    fileprivate typealias StartDeviceFn = @convention(c) (UnsafeRawPointer, Int32) -> Int32
    fileprivate typealias StopDeviceFn = @convention(c) (UnsafeRawPointer) -> Int32

    /// Static C callback registered with `MTRegisterContactFrameCallback`.
    private static let contactCallback: ContactCallbackFn = { device, buffer, count, timestamp, _ in
        let deviceKey = device.map { UInt(bitPattern: $0) } ?? 0
        if count == 0 {
            // Deliver empty lift frames so recognizers reset baselines when the last finger leaves.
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
            // Use unaligned loads because the private C buffer does not guarantee Swift field alignment.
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

    /// Loads `spec.frameworkPath` via `dlopen` and resolves all five required C symbols.
    static func loadFramework(spec: TouchFrameworkSpec) -> LoadAttempt {
        // `RTLD_NOW` catches missing dependencies eagerly; `RTLD_LOCAL` avoids polluting global symbols.
        guard let handle = dlopen(spec.frameworkPath, RTLD_NOW | RTLD_LOCAL) else {
            let detail = dlerror().map { String(cString: $0) } ?? "dlopen returned nil"
            return LoadAttempt(result: .failed("cannot load MultitouchSupport (\(detail))"), handle: nil)
        }
        do {
            let functions = try LoadedFunctions(
                createList: resolveSymbol(handle, spec.createListSymbol, as: CreateListFn.self),
                registerCallback: resolveSymbol(handle, spec.registerCallbackSymbol, as: RegisterCallbackFn.self),
                unregisterCallback: resolveSymbol(handle, spec.unregisterCallbackSymbol, as: UnregisterCallbackFn.self),
                startDevice: resolveSymbol(handle, spec.startDeviceSymbol, as: StartDeviceFn.self),
                stopDevice: resolveSymbol(handle, spec.stopDeviceSymbol, as: StopDeviceFn.self)
            )
            return LoadAttempt(result: .loaded(functions), handle: handle)
        } catch {
            // Safe to close here: no callback was registered and no device was started.
            dlclose(handle)
            return LoadAttempt(result: .failed("missing MultitouchSupport symbol '\(error.name)'"), handle: nil)
        }
    }

    /// Stops routing callbacks to `monitorID` immediately so teardown never dispatches after stop.
    static func deactivateHub(id monitorID: ObjectIdentifier) {
        ActiveTouchHub.deactivate(id: monitorID)
    }

    /// Re-enumerates hardware devices, registers the contact callback, and starts streaming.
    static func attachDevices(
        session: HardwareSession,
        functions: LoadedFunctions,
        monitorID: ObjectIdentifier,
        isStillCurrent: () -> Bool,
        deliver: @escaping @Sendable (TouchFrame, UInt) -> Void
    ) -> AttachOutcome {
        detachDevices(session: session, functions: functions, monitorID: monitorID)

        guard let list = functions.createList()?.takeRetainedValue() else {
            return .noDevices
        }
        let total = CFArrayGetCount(list)
        guard total > 0 else {
            return .noDevices
        }

        // Re-check after `createList()` so a concurrent stop or sleep never activates the hub or
        // starts hardware devices for a superseded generation.
        guard isStillCurrent() else { return .superseded }
        ActiveTouchHub.activate(id: monitorID, deliver: deliver)
        var startedIndices: [CFIndex] = []
        startedIndices.reserveCapacity(total)
        for index in 0 ..< total {
            guard let device = CFArrayGetValueAtIndex(list, index) else { continue }
            functions.registerCallback(device, contactCallback)
            if functions.startDevice(device, 0) == 0 {
                startedIndices.append(index)
            } else {
                // Undo registration immediately if hardware start fails so no orphan callback remains.
                functions.unregisterCallback(device, contactCallback)
            }
        }
        guard !startedIndices.isEmpty else {
            ActiveTouchHub.deactivate(id: monitorID)
            return .noDevices
        }
        session.deviceList = list
        session.startedIndices = startedIndices
        return .attached(deviceCount: startedIndices.count)
    }

    /// Unregisters callbacks, drains in-flight multitouch thread callbacks, and stops all devices.
    static func detachDevices(
        session: HardwareSession,
        functions: LoadedFunctions,
        monitorID: ObjectIdentifier
    ) {
        ActiveTouchHub.deactivate(id: monitorID)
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

    private static func resolveSymbol<T>(
        _ handle: UnsafeMutableRawPointer,
        _ name: String,
        as _: T.Type
    ) throws(MissingSymbolError) -> T {
        guard let address = dlsym(handle, name) else {
            throw MissingSymbolError(name: name)
        }
        return unsafeBitCast(address, to: T.self)
    }
}
