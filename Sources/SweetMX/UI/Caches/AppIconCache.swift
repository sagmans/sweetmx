// Asynchronous application icon and dominant-color cache for launcher rows and preview headers.
//
// Keeps disk icon lookups and 16x16 bitmap averaging off the main actor so list scrolling and search
// typing stay responsive while injected providers run synchronously for deterministic snapshots.

import AppKit
import SwiftUI
import Synchronization

/// Loaded off the main thread by `AppIconCache`, so providers must be nonisolated and thread-safe.
nonisolated protocol AppIconProviding: Sendable {
    /// The icon for the bundle at `forBundlePath`. Called off the main thread, so it must not touch UI state.
    func icon(forBundlePath: String) -> NSImage
}

/// Production provider: asks the workspace, so icons match what Finder shows for the same bundle.
nonisolated struct SystemAppIconProvider: AppIconProviding {
    /// Reads the file icon from the system, which can block on disk, hence the background loading.
    func icon(forBundlePath: String) -> NSImage {
        NSWorkspace.shared.icon(forFile: forBundlePath)
    }
}

/// Icons and derived average colors load off the main actor, so the type opts out of default
/// main-actor isolation. `@unchecked Sendable` is safe because all scheduler and waiter state sits
/// inside `state` (`Mutex`), while the remaining properties are immutable or thread-safe `NSCache`.
final nonisolated class AppIconCache: @unchecked Sendable {
    /// Posted on the main queue when a requested icon or its derived average color finishes loading,
    /// so notification observers can redraw without waking on unrequested background prewarms.
    static let didLoad = Notification.Name("sweetmx.appIconCache.didLoad")
    /// Key of the bundle path in the load notification's user info.
    static let pathKey = "bundlePath"

    /// Distinguishes a cached icon (including an empty image) from a placeholder awaiting load.
    enum IconState: Sendable {
        case pending(NSImage)
        case cached(NSImage)

        var image: NSImage {
            switch self {
            case let .pending(image), let .cached(image): image
            }
        }
    }

    /// Distinguishes a transparent icon with no glow (`.cached(nil)`) from a pending average pass.
    enum ColorState: Sendable {
        case pending
        case cached(Color?)
    }

    /// Active/interactive icon lifecycle; unstarted prewarms stay solely in `prewarmLane.pending`.
    private enum IconJobState: Equatable {
        case queued
        case running(notify: Bool)
    }

    /// Separates visible row requests from background prewarming so queued bundles never block live UI.
    private enum IconLane {
        case interactive
        case prewarm
    }

    /// O(1) FIFO path queue that resets storage once drained so skipped or completed entries do not
    /// shift large arrays on every pop.
    private struct PathQueue {
        private var items: [String] = []
        private var head = 0

        var isEmpty: Bool {
            head >= items.count
        }

        mutating func push(_ path: String) {
            items.append(path)
        }

        mutating func pop() -> String? {
            guard head < items.count else { return nil }
            let path = items[head]
            head += 1
            if head >= items.count {
                items.removeAll(keepingCapacity: false)
                head = 0
            }
            return path
        }

        mutating func replace(with next: [String]) {
            items = next
            head = 0
        }

        mutating func append(contentsOf next: [String]) {
            if head > 0 {
                items.removeFirst(head)
                head = 0
            }
            items.append(contentsOf: next)
        }
    }

    /// Pending queue and single-worker drain flag for one `IconLane`.
    private struct LaneState {
        var pending = PathQueue()
        var isDraining = false
    }

    /// Monotonic-ID continuation registry scoped per bundle path so cancellations clean up cleanly
    /// without CSPRNG `UUID` allocation per row miss.
    private struct WaiterMap<Value: Sendable> {
        private var entries: [String: [UInt64: CheckedContinuation<Value, Never>]] = [:]

        mutating func insert(_ continuation: CheckedContinuation<Value, Never>, id: UInt64, for path: String) {
            entries[path, default: [:]][id] = continuation
        }

        mutating func remove(id: UInt64, for path: String) -> CheckedContinuation<Value, Never>? {
            let removed = entries[path]?.removeValue(forKey: id)
            if entries[path]?.isEmpty == true {
                entries.removeValue(forKey: path)
            }
            return removed
        }

        mutating func takeAll(for path: String) -> [CheckedContinuation<Value, Never>] {
            entries.removeValue(forKey: path).map { Array($0.values) } ?? []
        }

        mutating func drainAll() -> [CheckedContinuation<Value, Never>] {
            let drained = entries.values.flatMap(\.values)
            entries.removeAll()
            return drained
        }
    }

    /// Outcome returned from a locked waiter-registration step before releasing `state`.
    private enum WaitDecision<Value: Sendable, Start> {
        case resumeNow(Value)
        case wait(start: Start?)
    }

    /// All mutable scheduling and waiter state protected by `state` so cache checks, promotions,
    /// and waiter registration happen atomically with no missed-wakeup gap.
    private struct SchedulerState {
        var iconJobs: [String: IconJobState] = [:]
        var interactiveLane = LaneState()
        var prewarmLane = LaneState()
        var inFlightAverages: Set<String> = []
        var iconWaiters = WaiterMap<NSImage?>()
        var averageWaiters = WaiterMap<ColorState>()
    }

    /// Bounds the average memo above the apps a typical Mac has installed, so scrolling the full list
    /// never recomputes a glow, while memory stays capped.
    private static let averageCountLimit = 1024

    private let loader: AppIconProviding
    private let loadsAsynchronously: Bool
    private let cache = NSCache<NSString, NSImage>()
    /// Dedicated high-priority worker so visible rows bypass queued background prewarms even while a
    /// slow disk icon lookup is running on `prewarmQueue`.
    private let interactiveQueue = DispatchQueue(label: "sweetmx.icons.interactive", qos: .userInitiated)
    /// Background prewarm worker drained in display order without waking views on unrequested entries.
    private let prewarmQueue = DispatchQueue(label: "sweetmx.icons.prewarm", qos: .utility)
    /// Isolates 16x16 bitmap averaging from icon disk reads so row glows land promptly after icons.
    private let averageQueue = DispatchQueue(label: "sweetmx.icons.average", qos: .userInitiated)
    private let state = Mutex(SchedulerState())
    /// Allocated before `withTaskCancellationHandler` so `onCancel` always sees the exact waiter ID.
    private let nextWaiterID = Atomic<UInt64>(0)

    /// Averages are cached apart from icons because they are derived data: a missing average must never
    /// block or re-trigger icon loading. The box lets "icon has no usable color" be cached too.
    private let averages = NSCache<NSString, AverageColorBox>()

    /// Reference wrapper required by `NSCache` so an icon with no usable color stays distinct from a cache miss.
    private final class AverageColorBox {
        let color: Color?
        init(_ color: Color?) {
            self.color = color
        }
    }

    /// Shared empty image (zero representations) returned while loading so views show the fallback symbol without allocating.
    private let placeholder: NSImage

    /// - Parameters:
    ///   - loader: Icon lookup implementation (`SystemAppIconProvider` in production).
    ///   - loadsAsynchronously: Overrides async queuing for deterministic tests; defaults to `true`
    ///     only for `SystemAppIconProvider` so snapshots keep synchronous rendering.
    init(loader: AppIconProviding, loadsAsynchronously: Bool? = nil) {
        self.loader = loader
        self.loadsAsynchronously = loadsAsynchronously ?? (loader is SystemAppIconProvider)
        averages.countLimit = Self.averageCountLimit
        placeholder = NSImage(size: NSSize(width: 24, height: 24))
    }

    deinit {
        let pending = state.withLock { state in
            (icons: state.iconWaiters.drainAll(), averages: state.averageWaiters.drainAll())
        }
        for continuation in pending.icons {
            continuation.resume(returning: nil)
        }
        for continuation in pending.averages {
            continuation.resume(returning: .pending)
        }
    }

    /// Returns at once, so a list never waits on disk: the cached icon, or a placeholder while a background
    /// load runs. Views redraw when the load completes to swap the real icon in.
    func icon(forBundlePath bundlePath: String) -> NSImage {
        iconState(forBundlePath: bundlePath).image
    }

    /// Returns the icon plus whether it came from `cache`, promoting any queued or in-flight prewarm
    /// so visible rows load first and notify completion.
    func iconState(forBundlePath bundlePath: String) -> IconState {
        if let cached = cache.object(forKey: bundlePath as NSString) {
            return .cached(cached)
        }

        // Tests and previews inject a lightweight icon provider; keep it synchronous for deterministic snapshots.
        if !loadsAsynchronously {
            let icon = loader.icon(forBundlePath: bundlePath)
            cache.setObject(icon, forKey: bundlePath as NSString)
            return .cached(icon)
        }

        let outcome = state.withLock { state -> (cached: NSImage?, startInteractive: Bool) in
            if let cached = cache.object(forKey: bundlePath as NSString) {
                return (cached, false)
            }
            return (nil, scheduleInteractiveLocked(&state, bundlePath: bundlePath))
        }
        if outcome.startInteractive {
            dispatchNext(on: .interactive)
        }
        if let cached = outcome.cached {
            return .cached(cached)
        }
        return .pending(placeholder)
    }

    /// Returns the dominant tone plus whether `averages` holds a finished entry, distinguishing a
    /// transparent icon from a pending computation.
    func averageColorState(forBundlePath bundlePath: String, fallbackIcon: NSImage? = nil) -> ColorState {
        if let cached = averages.object(forKey: bundlePath as NSString) {
            return .cached(cached.color)
        }
        // Same synchronous path as `iconState(forBundlePath:)` for injected providers, so snapshots stay stable.
        if !loadsAsynchronously {
            let loaded = cache.object(forKey: bundlePath as NSString) ?? fallbackIcon ?? loader.icon(forBundlePath: bundlePath)
            cache.setObject(loaded, forKey: bundlePath as NSString)
            let color = Self.averageColor(of: loaded)
            averages.setObject(AverageColorBox(color), forKey: bundlePath as NSString)
            return .cached(color)
        }
        guard let loaded = cache.object(forKey: bundlePath as NSString) ?? fallbackIcon else {
            return .pending
        }
        let shouldStart = state.withLock { $0.inFlightAverages.insert(bundlePath).inserted }
        if shouldStart {
            dispatchAverage(bundlePath: bundlePath, icon: loaded)
        }
        return .pending
    }

    /// Awaits icon completion atomically with cache lookup and returns the loaded `NSImage` directly
    /// so views remain immune to `NSCache` eviction between completion and redraw.
    func ensureIconLoaded(bundlePath: String) async -> NSImage? {
        guard loadsAsynchronously else { return cache.object(forKey: bundlePath as NSString) }
        if let cached = cache.object(forKey: bundlePath as NSString) {
            return cached
        }
        return await awaitWaiter(
            waiters: \.iconWaiters,
            path: bundlePath,
            cancelledValue: nil,
            registerLocked: { state in
                if let cached = cache.object(forKey: bundlePath as NSString) {
                    return .resumeNow(cached)
                }
                return .wait(start: scheduleInteractiveLocked(&state, bundlePath: bundlePath) ? () : nil)
            },
            start: { (_: Void) in dispatchNext(on: .interactive) }
        )
    }

    /// Awaits average-color completion atomically with cache lookup, falling back to `fallbackIcon`
    /// when `NSCache` evicted the backing image after the view already received it.
    func ensureAverageLoaded(bundlePath: String, fallbackIcon: NSImage? = nil) async -> ColorState {
        guard loadsAsynchronously else { return averageColorState(forBundlePath: bundlePath, fallbackIcon: fallbackIcon) }
        if let cached = averages.object(forKey: bundlePath as NSString) {
            return .cached(cached.color)
        }
        return await awaitWaiter(
            waiters: \.averageWaiters,
            path: bundlePath,
            cancelledValue: .pending,
            registerLocked: { state in
                if let cached = averages.object(forKey: bundlePath as NSString) {
                    return .resumeNow(.cached(cached.color))
                }
                guard let icon = cache.object(forKey: bundlePath as NSString) ?? fallbackIcon else {
                    return .resumeNow(.pending)
                }
                let shouldStart = state.inFlightAverages.insert(bundlePath).inserted
                return .wait(start: shouldStart ? icon : nil)
            },
            start: { icon in dispatchAverage(bundlePath: bundlePath, icon: icon) }
        )
    }

    /// Shared atomic check-and-register continuation helper keeping cancellation and double-resume
    /// invariants in one place for both icon and average-color waits.
    private func awaitWaiter<Value: Sendable, Start>(
        waiters keyPath: WritableKeyPath<SchedulerState, WaiterMap<Value>> & Sendable,
        path: String,
        cancelledValue: Value,
        registerLocked: (inout SchedulerState) -> WaitDecision<Value, Start>,
        start: (Start) -> Void
    ) async -> Value {
        let waiterID = nextWaiterID.wrappingAdd(1, ordering: .relaxed).newValue
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let decision = state.withLock { state -> WaitDecision<Value, Start> in
                    if Task.isCancelled {
                        return .resumeNow(cancelledValue)
                    }
                    let outcome = registerLocked(&state)
                    if case .wait = outcome {
                        state[keyPath: keyPath].insert(continuation, id: waiterID, for: path)
                    }
                    return outcome
                }
                switch decision {
                case let .resumeNow(value):
                    continuation.resume(returning: value)
                case let .wait(payload):
                    if let payload {
                        start(payload)
                    }
                }
            }
        } onCancel: {
            let removed = state.withLock { $0[keyPath: keyPath].remove(id: waiterID, for: path) }
            removed?.resume(returning: cancelledValue)
        }
    }

    private func dispatchAverage(bundlePath: String, icon: NSImage) {
        averageQueue.async { [weak self] in
            guard let self else { return }
            let color = Self.averageColor(of: icon)
            averages.setObject(AverageColorBox(color), forKey: bundlePath as NSString)
            let waiters = state.withLock { state -> [CheckedContinuation<ColorState, Never>] in
                state.inFlightAverages.remove(bundlePath)
                return state.averageWaiters.takeAll(for: bundlePath)
            }
            for continuation in waiters {
                continuation.resume(returning: .cached(color))
            }
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.didLoad, object: nil, userInfo: [Self.pathKey: bundlePath])
            }
        }
    }

    /// Side in pixels of the bitmap an icon is drawn into before averaging. Downsampling straight to one
    /// pixel samples only a few source pixels, which skews high-contrast icons; 16x16 keeps the work tiny
    /// while every region of the icon counts.
    private static let averageBitmapSide = 16
    /// Pixels more transparent than this barely contribute to how an icon looks, so a mostly empty icon
    /// yields no glow instead of a muddy one.
    private static let minimumCoverage: CGFloat = 0.2
    private static let bytesPerPixel = 4
    private static let bitsPerComponent = 8
    private static let maxComponent: CGFloat = 255
    /// Byte order of one premultiplied RGBA pixel in the bitmap.
    private static let redOffset = 0
    private static let greenOffset = 1
    private static let blueOffset = 2
    private static let alphaOffset = 3
    /// Upper bound of a color component; rounding in premultiplied data can push a channel slightly over.
    private static let maxUnitComponent: CGFloat = 1

    /// Mean color of the opaque part of the icon, or nil when it is too transparent to have one.
    private static func averageColor(of icon: NSImage) -> Color? {
        var rect = CGRect(origin: .zero, size: icon.size)
        guard let image = icon.cgImage(forProposedRect: &rect, context: nil, hints: nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let pixelCount = averageBitmapSide * averageBitmapSide
        var pixels = [UInt8](repeating: 0, count: bytesPerPixel * pixelCount)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: averageBitmapSide,
                height: averageBitmapSide,
                bitsPerComponent: bitsPerComponent,
                bytesPerRow: bytesPerPixel * averageBitmapSide,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: averageBitmapSide, height: averageBitmapSide))
            return true
        }
        guard drawn else { return nil }
        var sums = (red: 0.0, green: 0.0, blue: 0.0, alpha: 0.0)
        for start in stride(from: 0, to: pixels.count, by: bytesPerPixel) {
            sums.red += Double(pixels[start + redOffset])
            sums.green += Double(pixels[start + greenOffset])
            sums.blue += Double(pixels[start + blueOffset])
            sums.alpha += Double(pixels[start + alphaOffset])
        }
        let coverage = CGFloat(sums.alpha) / (maxComponent * CGFloat(pixelCount))
        guard coverage >= minimumCoverage else { return nil }
        // The bitmap is premultiplied, so dividing the channel sums by the alpha sum weights each pixel by
        // how visible it is and recovers the color of the opaque part.
        func unit(_ sum: Double) -> CGFloat {
            min(CGFloat(sum / sums.alpha), maxUnitComponent)
        }
        return Color(.sRGB, red: unit(sums.red), green: unit(sums.green), blue: unit(sums.blue))
    }

    /// Loads icons ahead of use without notifying: nothing is showing a placeholder for them yet, so a
    /// notification per icon would only make views redraw for no change. When `replaceQueued` is true,
    /// unstarted prewarm candidates are swapped to the latest display order (including empty to clear
    /// stale entries after an empty rescan).
    func prewarm(bundlePaths: [String], replaceQueued: Bool = false) {
        guard loadsAsynchronously, replaceQueued || !bundlePaths.isEmpty else { return }
        var seen = Set<String>(minimumCapacity: bundlePaths.count)
        let deduped = bundlePaths.filter {
            seen.insert($0).inserted && cache.object(forKey: $0 as NSString) == nil
        }

        let startPrewarm = state.withLock { state -> Bool in
            if replaceQueued {
                state.prewarmLane.pending.replace(with: deduped)
            } else {
                state.prewarmLane.pending.append(contentsOf: deduped)
            }
            guard !state.prewarmLane.pending.isEmpty, !state.prewarmLane.isDraining else { return false }
            state.prewarmLane.isDraining = true
            return true
        }
        if startPrewarm {
            dispatchNext(on: .prewarm)
        }
    }

    /// Schedules an interactive load or upgrades an already-running prewarm so `didLoad` fires.
    private func scheduleInteractiveLocked(_ state: inout SchedulerState, bundlePath: String) -> Bool {
        switch state.iconJobs[bundlePath] {
        case nil:
            state.iconJobs[bundlePath] = .queued
            state.interactiveLane.pending.push(bundlePath)
        case .running(notify: false):
            state.iconJobs[bundlePath] = .running(notify: true)
        case .queued, .running(notify: true):
            break
        }
        guard !state.interactiveLane.pending.isEmpty, !state.interactiveLane.isDraining else { return false }
        state.interactiveLane.isDraining = true
        return true
    }

    private func laneKeyPath(for lane: IconLane) -> WritableKeyPath<SchedulerState, LaneState> & Sendable {
        lane == .interactive ? \.interactiveLane : \.prewarmLane
    }

    private func dispatchNext(on lane: IconLane) {
        let queue = lane == .interactive ? interactiveQueue : prewarmQueue
        queue.async { [weak self] in
            self?.runNext(on: lane)
        }
    }

    private func runNext(on lane: IconLane) {
        let lanePath = laneKeyPath(for: lane)
        var waitersToWake: [(continuations: [CheckedContinuation<NSImage?, Never>], image: NSImage)] = []

        let nextPath = state.withLock { state -> String? in
            while let candidate = state[keyPath: lanePath].pending.pop() {
                if let cached = cache.object(forKey: candidate as NSString) {
                    if lane == .interactive, state.iconJobs[candidate] == .queued {
                        state.iconJobs.removeValue(forKey: candidate)
                    }
                    let waiters = state.iconWaiters.takeAll(for: candidate)
                    if !waiters.isEmpty {
                        waitersToWake.append((waiters, cached))
                    }
                    continue
                }
                if lane == .interactive {
                    guard state.iconJobs[candidate] == .queued else { continue }
                    state.iconJobs[candidate] = .running(notify: true)
                } else {
                    guard state.iconJobs[candidate] == nil else { continue }
                    state.iconJobs[candidate] = .running(notify: false)
                }
                return candidate
            }
            state[keyPath: lanePath].isDraining = false
            return nil
        }

        for entry in waitersToWake {
            for continuation in entry.continuations {
                continuation.resume(returning: entry.image)
            }
        }
        guard let nextPath else { return }
        finishIconLoad(bundlePath: nextPath)
        dispatchNext(on: lane)
    }

    /// Writes the loaded icon before clearing job state so every woken waiter and observer sees the hit.
    private func finishIconLoad(bundlePath: String) {
        let icon = loader.icon(forBundlePath: bundlePath)
        cache.setObject(icon, forKey: bundlePath as NSString)
        let completion = state.withLock { state -> (shouldNotify: Bool, waiters: [CheckedContinuation<NSImage?, Never>]) in
            let finished = state.iconJobs.removeValue(forKey: bundlePath)
            let waiters = state.iconWaiters.takeAll(for: bundlePath)
            return (finished == .running(notify: true), waiters)
        }
        for continuation in completion.waiters {
            continuation.resume(returning: icon)
        }
        if completion.shouldNotify {
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: Self.didLoad,
                    object: nil,
                    userInfo: [Self.pathKey: bundlePath]
                )
            }
        }
    }
}
