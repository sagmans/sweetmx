// Deterministic regression tests for AppIconCache prioritization, notification upgrades, and live AppIconView updates.

import AppKit
@testable import SweetMX
import SwiftUI
import Synchronization
import XCTest

/// Deterministic controllable icon provider letting tests block, inspect call order, and count loads
/// without touching disk or `NSWorkspace`.
private final nonisolated class GatedIconProvider: AppIconProviding, @unchecked Sendable {
    private struct State {
        var calls: [String] = []
        var callCounts: [String: Int] = [:]
        var gates: [String: DispatchSemaphore] = [:]
        var started: [String: DispatchSemaphore] = [:]
        var images: [String: NSImage] = [:]
    }

    private let state = Mutex(State())
    private let defaultImage: NSImage

    init(defaultImage: NSImage = makeSolidIcon(red: 0.9, green: 0.1, blue: 0.1, alpha: 1.0)) {
        self.defaultImage = defaultImage
    }

    func setImage(_ image: NSImage, for path: String) {
        state.withLock { $0.images[path] = image }
    }

    func blockPath(_ path: String) -> (started: DispatchSemaphore, release: DispatchSemaphore) {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        state.withLock {
            $0.started[path] = started
            $0.gates[path] = release
        }
        return (started, release)
    }

    func calls() -> [String] {
        state.withLock { $0.calls }
    }

    func callCount(for path: String) -> Int {
        state.withLock { $0.callCounts[path, default: 0] }
    }

    func icon(forBundlePath path: String) -> NSImage {
        let (started, gate, image) = state.withLock { state -> (DispatchSemaphore?, DispatchSemaphore?, NSImage) in
            state.calls.append(path)
            state.callCounts[path, default: 0] += 1
            return (state.started[path], state.gates[path], state.images[path] ?? defaultImage)
        }
        started?.signal()
        if let gate {
            _ = gate.wait(timeout: .now() + .seconds(5))
        }
        return image
    }
}

/// Builds a crisp opaque sRGB bitmap icon so color assertions distinguish loaded artwork from `app.dashed`.
private nonisolated func makeSolidIcon(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat, side: Int = 32) -> NSImage {
    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(
              data: nil,
              width: side,
              height: side,
              bitsPerComponent: 8,
              bytesPerRow: side * 4,
              space: colorSpace,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          )
    else {
        return NSImage(size: NSSize(width: side, height: side))
    }
    context.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha))
    context.fill(CGRect(x: 0, y: 0, width: side, height: side))
    guard let cgImage = context.makeImage() else {
        return NSImage(size: NSSize(width: side, height: side))
    }
    let image = NSImage(size: NSSize(width: side, height: side))
    image.addRepresentation(NSBitmapImageRep(cgImage: cgImage))
    return image
}

/// Renders `view` into an 8-bit premultiplied RGBA sRGB pixel buffer so color checks are fast and
/// independent of backing format or display color space.
@MainActor
private func renderRGBA(of view: NSView) -> (pixels: [UInt8], width: Int, height: Int)? {
    view.layoutSubtreeIfNeeded()
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
    view.cacheDisplay(in: view.bounds, to: rep)
    guard let cgImage = rep.cgImage, let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    let width = cgImage.width
    let height = cgImage.height
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let ok = pixels.withUnsafeMutableBytes { buffer -> Bool in
        guard let context = CGContext(
            data: buffer.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
    return ok ? (pixels, width, height) : nil
}

/// Counts pixels with strong red dominance in a rendered view bitmap to prove artwork swapped in live.
@MainActor
private func countRedPixels(in view: NSView) -> Int {
    guard let rendered = renderRGBA(of: view) else { return 0 }
    let pixels = rendered.pixels
    var redPixels = 0
    for offset in stride(from: 0, to: pixels.count, by: 4) {
        let a = pixels[offset + 3]
        guard a > 51 else { continue }
        let r = Int(pixels[offset])
        let g = Int(pixels[offset + 1])
        let b = Int(pixels[offset + 2])
        if Double(r) / Double(a) > 0.55, r - g > Int(Double(a) * 0.25), r - b > Int(Double(a) * 0.25) {
            redPixels += 1
        }
    }
    return redPixels
}

/// Counts soft translucent red glow pixels outside a centered square icon frame.
@MainActor
private func countRedGlowPixels(in view: NSView, iconSize: CGFloat) -> Int {
    guard let rendered = renderRGBA(of: view) else { return 0 }
    let pixels = rendered.pixels
    let width = rendered.width
    let height = rendered.height
    let scaleX = CGFloat(width) / max(view.bounds.width, 1)
    let scaleY = CGFloat(height) / max(view.bounds.height, 1)
    let innerHalfW = (iconSize / 2) * scaleX + 1
    let innerHalfH = (iconSize / 2) * scaleY + 1
    let midX = CGFloat(width) / 2
    let midY = CGFloat(height) / 2
    var glowPixels = 0
    for y in 0 ..< height {
        for x in 0 ..< width {
            if abs(CGFloat(x) - midX) <= innerHalfW, abs(CGFloat(y) - midY) <= innerHalfH {
                continue
            }
            let offset = (y * width + x) * 4
            let a = pixels[offset + 3]
            guard a > 5 else { continue }
            let r = Int(pixels[offset])
            let g = Int(pixels[offset + 1])
            let b = Int(pixels[offset + 2])
            if r > g + 12, r > b + 12 {
                glowPixels += 1
            }
        }
    }
    return glowPixels
}

/// Polls the run loop briefly until `predicate` holds, failing clearly on timeout.
@MainActor
private func waitForCondition(
    timeout: TimeInterval = 3.0,
    description: String,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ predicate: () -> Bool
) {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while Date() < deadline {
        if predicate() {
            return
        }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
    }
    XCTAssertTrue(predicate(), "Timed out waiting for: \(description)", file: file, line: line)
}

private func isCached(_ state: AppIconCache.IconState) -> Bool {
    if case .cached = state {
        return true
    }
    return false
}

private func isCached(_ state: AppIconCache.ColorState) -> Bool {
    if case .cached = state {
        return true
    }
    return false
}

private func cachedColor(_ state: AppIconCache.ColorState) -> Color? {
    if case let .cached(color) = state {
        return color
    }
    return nil
}

final class AppIconCacheTests: XCTestCase {
    func testPrewarmUpgradeNotifiesRunningPathWithoutDuplicateLoadOrPrewarmStorm() {
        let upgradedPath = "/Applications/Upgraded.app"
        let quietPath = "/Applications/Quiet.app"
        let provider = GatedIconProvider()
        let upgradedGate = provider.blockPath(upgradedPath)
        let quietGate = provider.blockPath(quietPath)
        let cache = AppIconCache(loader: provider, loadsAsynchronously: true)
        defer {
            upgradedGate.release.signal()
            quietGate.release.signal()
        }

        let upgradedLoaded = expectation(description: "didLoad posted for upgraded in-flight prewarm")
        let quietUnexpected = expectation(description: "didLoad must not post for unrequested prewarm")
        quietUnexpected.isInverted = true

        let token = NotificationCenter.default.addObserver(
            forName: AppIconCache.didLoad,
            object: nil,
            queue: .main
        ) { note in
            let path = note.userInfo?[AppIconCache.pathKey] as? String
            if path == upgradedPath {
                upgradedLoaded.fulfill()
            } else if path == quietPath {
                quietUnexpected.fulfill()
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        cache.prewarm(bundlePaths: [upgradedPath, quietPath])
        XCTAssertEqual(upgradedGate.started.wait(timeout: .now() + .seconds(2)), .success)

        let initial = cache.iconState(forBundlePath: upgradedPath)
        XCTAssertFalse(isCached(initial))
        XCTAssertTrue(initial.image.representations.isEmpty)

        upgradedGate.release.signal()
        XCTAssertEqual(quietGate.started.wait(timeout: .now() + .seconds(2)), .success)
        quietGate.release.signal()

        wait(for: [upgradedLoaded], timeout: 2.0)
        wait(for: [quietUnexpected], timeout: 0.25)
        XCTAssertEqual(provider.callCount(for: upgradedPath), 1, "Upgrading an in-flight load must not call the loader twice")
        XCTAssertTrue(isCached(cache.iconState(forBundlePath: upgradedPath)))
        XCTAssertTrue(isCached(cache.iconState(forBundlePath: quietPath)))
    }

    func testVisibleRequestPreemptsQueuedPrewarmsWhilePrewarmIsBlocked() {
        let blockerPath = "/Applications/Blocker.app"
        let hiddenPaths = (0 ..< 20).map { "/Applications/Hidden\($0).app" }
        let targetPath = "/Applications/Target.app"
        let provider = GatedIconProvider()
        let blockerGate = provider.blockPath(blockerPath)
        let cache = AppIconCache(loader: provider, loadsAsynchronously: true)

        let targetLoaded = expectation(description: "Target loaded ahead of stalled prewarms")
        let token = NotificationCenter.default.addObserver(
            forName: AppIconCache.didLoad,
            object: nil,
            queue: .main
        ) { note in
            if note.userInfo?[AppIconCache.pathKey] as? String == targetPath {
                targetLoaded.fulfill()
            }
        }
        defer {
            blockerGate.release.signal()
            NotificationCenter.default.removeObserver(token)
        }

        cache.prewarm(bundlePaths: [blockerPath] + hiddenPaths + [targetPath])
        XCTAssertEqual(blockerGate.started.wait(timeout: .now() + .seconds(2)), .success)

        _ = cache.icon(forBundlePath: targetPath)
        wait(for: [targetLoaded], timeout: 2.0)

        XCTAssertEqual(provider.callCount(for: targetPath), 1)
        XCTAssertEqual(
            hiddenPaths.reduce(0) { $0 + provider.callCount(for: $1) },
            0,
            "Hidden queued prewarms must not run before visible target finishes"
        )
    }

    func testAverageColorDoesNotBlockBehindStalledPrewarmQueue() {
        let blockerPath = "/Applications/Blocker.app"
        let targetPath = "/Applications/GlowTarget.app"
        let provider = GatedIconProvider()
        let blockerGate = provider.blockPath(blockerPath)
        let cache = AppIconCache(loader: provider, loadsAsynchronously: true)

        let iconReady = expectation(description: "Target icon loaded")
        let averageReady = expectation(description: "Target average loaded while prewarm is blocked")
        let notifications = Atomic<Int>(0)
        let token = NotificationCenter.default.addObserver(
            forName: AppIconCache.didLoad,
            object: nil,
            queue: .main
        ) { note in
            guard note.userInfo?[AppIconCache.pathKey] as? String == targetPath else { return }
            let count = notifications.add(1, ordering: .relaxed).newValue
            if count == 1 {
                iconReady.fulfill()
            } else if count == 2 {
                averageReady.fulfill()
            }
        }
        defer {
            blockerGate.release.signal()
            NotificationCenter.default.removeObserver(token)
        }

        cache.prewarm(bundlePaths: [blockerPath])
        XCTAssertEqual(blockerGate.started.wait(timeout: .now() + .seconds(2)), .success)

        _ = cache.icon(forBundlePath: targetPath)
        wait(for: [iconReady], timeout: 2.0)

        XCTAssertFalse(isCached(cache.averageColorState(forBundlePath: targetPath)))
        wait(for: [averageReady], timeout: 2.0)
        let finalState = cache.averageColorState(forBundlePath: targetPath)
        XCTAssertTrue(isCached(finalState))
        XCTAssertNotNil(cachedColor(finalState))
    }

    @MainActor
    func testPrewarmReplaceQueuedReordersUnstartedEntriesAndClearsOnEmpty() {
        let blockerPath = "/Applications/Blocker.app"
        let stalePath = "/Applications/Stale.app"
        let pathA = "/Applications/A.app"
        let pathB = "/Applications/B.app"
        let recentPath = "/Applications/Recent.app"
        let provider = GatedIconProvider()
        let blockerGate = provider.blockPath(blockerPath)
        let cache = AppIconCache(loader: provider, loadsAsynchronously: true)
        defer { blockerGate.release.signal() }

        cache.prewarm(bundlePaths: [blockerPath, stalePath, pathA, pathB])
        XCTAssertEqual(blockerGate.started.wait(timeout: .now() + .seconds(2)), .success)

        cache.prewarm(bundlePaths: [recentPath, pathB, pathA], replaceQueued: true)
        blockerGate.release.signal()

        // Poll the provider rather than `cache.iconState(forBundlePath: pathA)`, which intentionally promotes `pathA`.
        waitForCondition(timeout: 2.0, description: "reordered prewarm queue finishes all 4 loads") {
            provider.calls().count == 4
        }

        XCTAssertEqual(provider.calls(), [blockerPath, recentPath, pathB, pathA])
        XCTAssertEqual(provider.callCount(for: stalePath), 0)

        let secondBlocker = "/Applications/Blocker2.app"
        let droppedPath = "/Applications/Dropped.app"
        let secondGate = provider.blockPath(secondBlocker)
        defer { secondGate.release.signal() }
        cache.prewarm(bundlePaths: [secondBlocker, droppedPath])
        XCTAssertEqual(secondGate.started.wait(timeout: .now() + .seconds(2)), .success)

        cache.prewarm(bundlePaths: [], replaceQueued: true)
        secondGate.release.signal()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        XCTAssertEqual(provider.callCount(for: droppedPath), 0)
    }

    func testOrderedBundlePathsPlacesRecentsFirstThenAlphabetical() {
        let alpha = ApplicationInfo(name: "Alpha", bundlePath: "/Applications/Alpha.app")
        let zulu = ApplicationInfo(name: "Zulu", bundlePath: "/Applications/Zulu.app")
        let bravo = ApplicationInfo(name: "Bravo", bundlePath: "/Applications/Bravo.app")
        let duplicate = ApplicationInfo(name: "Zulu", bundlePath: "/Applications/Zulu.app")
        let ordered = AlphabeticalAppRows.orderedBundlePaths(
            applications: [zulu, alpha, duplicate, bravo],
            recentPaths: ["/Applications/Missing.app", "/Applications/Zulu.app", "/Applications/Zulu.app"]
        )
        XCTAssertEqual(ordered, ["/Applications/Zulu.app", "/Applications/Alpha.app", "/Applications/Bravo.app"])
    }

    func testCachedEmptyIconAndTransparentAverageReportCached() {
        let emptyPath = "/Applications/Empty.app"
        let clearPath = "/Applications/Clear.app"
        let provider = GatedIconProvider()
        provider.setImage(NSImage(size: NSSize(width: 24, height: 24)), for: emptyPath)
        provider.setImage(makeSolidIcon(red: 0, green: 0, blue: 0, alpha: 0), for: clearPath)
        let cache = AppIconCache(loader: provider, loadsAsynchronously: false)

        let emptyState = cache.iconState(forBundlePath: emptyPath)
        XCTAssertTrue(isCached(emptyState))
        XCTAssertTrue(emptyState.image.representations.isEmpty)

        let clearColorState = cache.averageColorState(forBundlePath: clearPath)
        XCTAssertTrue(isCached(clearColorState))
        XCTAssertNil(cachedColor(clearColorState))
    }

    func testEnsureAverageLoadedUsesFallbackIconWhenCacheMisses() async {
        let path = "/Applications/EvictedIcon.app"
        let provider = GatedIconProvider()
        let cache = AppIconCache(loader: provider, loadsAsynchronously: true)
        let fallback = makeSolidIcon(red: 0.9, green: 0.1, blue: 0.1, alpha: 1.0)

        let colorState = await cache.ensureAverageLoaded(bundlePath: path, fallbackIcon: fallback)
        XCTAssertTrue(isCached(colorState))
        XCTAssertNotNil(cachedColor(colorState))
        XCTAssertEqual(provider.callCount(for: path), 0, "Fallback icon avoids reloading an already-displayed icon")
    }

    func testEnsureIconLoadedCancellationDoesNotLeakOrHang() async {
        let path = "/Applications/SlowCancel.app"
        let provider = GatedIconProvider()
        let gate = provider.blockPath(path)
        defer { gate.release.signal() }
        let cache = AppIconCache(loader: provider, loadsAsynchronously: true)

        let waiter = Task {
            await cache.ensureIconLoaded(bundlePath: path)
        }
        XCTAssertEqual(gate.started.wait(timeout: .now() + .seconds(2)), .success)
        waiter.cancel()
        let cancelledResult = await waiter.value
        XCTAssertNil(cancelledResult)

        gate.release.signal()
        let loaded = await cache.ensureIconLoaded(bundlePath: path)
        XCTAssertNotNil(loaded)
        XCTAssertTrue(isCached(cache.iconState(forBundlePath: path)))
        XCTAssertEqual(provider.callCount(for: path), 1)
    }

    @MainActor
    func testAppIconViewSwapsIconAndGlowLiveAfterDelayedLoad() throws {
        let path = "/Applications/LiveRow.app"
        let provider = GatedIconProvider()
        let gate = provider.blockPath(path)
        defer { gate.release.signal() }
        let cache = AppIconCache(loader: provider, loadsAsynchronously: true)

        let view = AppIconView(bundlePath: path, icons: cache, size: 32, glows: true)
            .padding(24)
            .background(Color.black)
        let window = SnapshotTestHarness.hostWindow(rootView: view, size: CGSize(width: 80, height: 80), look: .dark)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)

        XCTAssertEqual(gate.started.wait(timeout: .now() + .seconds(2)), .success)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(countRedPixels(in: host), 0, "Placeholder must render before icon load finishes")

        gate.release.signal()
        waitForCondition(description: "AppIconView swaps icon and glow in place") {
            countRedPixels(in: host) > 200 && countRedGlowPixels(in: host, iconSize: 32) > 20
        }
    }

    @MainActor
    func testAppIconViewUpdatesAfterImmediateAsyncRaceWithoutCloseReopen() throws {
        let provider = GatedIconProvider()
        let cache = AppIconCache(loader: provider, loadsAsynchronously: true)

        for index in 0 ..< 12 {
            let path = "/Applications/FastRace\(index).app"
            let view = AppIconView(bundlePath: path, icons: cache, size: 32, glows: false)
                .frame(width: 40, height: 40)
                .background(Color.black)
            let window = SnapshotTestHarness.hostWindow(rootView: view, size: CGSize(width: 40, height: 40), look: .dark)
            window.isReleasedWhenClosed = false
            let host = try XCTUnwrap(window.contentView)
            waitForCondition(description: "AppIconView race iteration \(index) shows red artwork") {
                countRedPixels(in: host) > 200
            }
            window.close()
        }
    }

    @MainActor
    func testAllAppIconViewConsumersUpdateLiveAfterPrewarmUpgrade() throws {
        try assertConsumerUpdatesLive(name: "AppRow") { cache, path in
            AppRow(data: AppRowData(id: path, name: "Crimson", location: nil, runs: [], isRecent: false), isSelected: false)
                .frame(width: 260, height: 48)
                .background(Color.black)
                .environment(\.appIcons, cache)
        }

        try assertConsumerUpdatesLive(name: "AppRankingInspectorView") { cache, path in
            let store = AppUsageStore(storageURL: nil, preferences: nil)
            store.recordPick(bundlePath: path)
            return AppRankingInspectorView(
                usageStore: store,
                installedApps: [ApplicationInfo(name: "Crimson", bundlePath: path)],
                verifiedInstalledPaths: [path],
                onReset: { _ in },
                onCleanUninstalled: {},
                onRequestClearAll: {}
            )
            .frame(width: 620, height: 220)
            .background(Color.black)
            .environment(\.appIcons, cache)
        }

        try assertConsumerUpdatesLive(name: "AppRankingDetailSheet") { cache, path in
            AppRankingDetailView(
                appName: "Crimson",
                explanation: AppRankingExplanation(
                    bundlePath: path,
                    match: SearchMatchPosition(query: "", tier: .none, score: 0, rank: nil, totalMatches: 0),
                    effectiveWeight: 1,
                    totalPicks: 1,
                    lastPickedAt: Date()
                ),
                isTrackingPaused: false,
                canReset: true,
                icons: cache,
                onReset: {},
                onOpenInspector: {},
                onClose: {}
            )
            .background(Color.black)
        }

        let clipBundleID = try XCTUnwrap(Bundle(path: "/System/Applications/Calculator.app")?.bundleIdentifier)
        let clipSource = try XCTUnwrap(SourceAppResolver.shared.app(forBundleID: clipBundleID))
        let clipItem = ClipboardItem(content: "hello", sourceBundleID: clipBundleID)
        let model = LauncherModel()
        model.show(mode: .clipboard)
        model.setClipboardMatches([ClipboardSearchMatch(item: clipItem, score: 0, matchedIndices: [])])
        try assertConsumerUpdatesLive(name: "ClipPreviewPane", targetPath: clipSource.path) { cache, _ in
            ClipPreviewPane(model: model)
                .frame(width: 460, height: 200)
                .background(Color.black)
                .environment(\.appIcons, cache)
        }
    }

    @MainActor
    private func assertConsumerUpdatesLive(
        name: String,
        targetPath: String = "/Applications/CrimsonConsumer.app",
        build: (AppIconCache, String) -> some View
    ) throws {
        let provider = GatedIconProvider()
        let gate = provider.blockPath(targetPath)
        defer { gate.release.signal() }
        let cache = AppIconCache(loader: provider, loadsAsynchronously: true)
        cache.prewarm(bundlePaths: [targetPath])
        XCTAssertEqual(gate.started.wait(timeout: .now() + .seconds(2)), .success, "\(name) prewarm failed to start")

        let view = build(cache, targetPath)
        let window = SnapshotTestHarness.hostWindow(rootView: view, size: CGSize(width: 620, height: 260), look: .dark)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(countRedPixels(in: host), 0, "\(name) should start on placeholder before gate release")

        gate.release.signal()
        waitForCondition(description: "\(name) swaps icon live after upgraded prewarm") {
            countRedPixels(in: host) > 50
        }
    }
}
