import Foundation
import os

/// What the person confirmed: the app and only the related items they ticked.
///
/// The sheet builds it and the executor consumes it, so nothing outside the ticked rows can move.
nonisolated struct UninstallRequest: Sendable {
    let target: UninstallTarget
    let items: [RelatedItem]
}

/// What happened to one item, so the result screen can tell the person exactly what moved and what did not.
nonisolated struct UninstallItemResult: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        /// `nil` when the Trash location is unknown (Finder does not report it).
        case moved(to: URL?)
        case notMoved(Reason)
    }

    /// One case per message the person can act on; `other` keeps the system's error for the log.
    enum Reason: Equatable, Sendable {
        case appStillRunning, targetChanged, becameSymlink, missing,
             permissionDenied, finderCancelled, finderConsentRefused,
             finderTimedOut, protectedByMacOS, appDidNotMove, other(domain: String, code: Int)
    }

    let url: URL
    let isApp: Bool
    let outcome: Outcome
}

/// The only code of the uninstall flow that moves anything. It quits the app, checks the app and
/// every ticked item again right before the move (the sheet may have been open for minutes), and
/// then moves each to the Trash, so every removal can be undone.
///
/// One failure never stops the next item, and the app goes first: when it stays, its files stay
/// too, because a half-removed app is worse than an untouched one.
final class UninstallExecutor {
    private static let logger = Logger(subsystem: LogSubsystem.name, category: "uninstall")

    /// Cocoa codes for the failures that need their own message.
    private nonisolated static let permissionCode = NSFileWriteNoPermissionError
    private nonisolated static let noSuchFileCodes: Set<Int> = [NSFileNoSuchFileError, NSFileReadNoSuchFileError]
    /// Domains for failures the system did not label itself, so a log line still says where they came from.
    private static let finderErrorDomain = "SweetMX.FinderAppleEvent"
    private static let stillPresentDomain = "SweetMX.AppStillPresent"
    private static let stillPresentCode = 0

    private let fileSystem: FileSystemProtocol
    private let workspace: WorkspaceProtocol
    private let finder: FinderTrashProtocol
    private let resolver: UninstallTargetResolver
    private let library: UserLibrary
    private let finderHandOffEnabled: Bool
    private let quitTimeout: Duration
    private let quitPollInterval: Duration

    /// `library` is the same value the scan used, so the final check and the scan agree on where the
    /// Library is. `finderHandOffEnabled`, `quitTimeout` and `quitPollInterval` are injectable so tests
    /// cover both policies and run in milliseconds; production uses the defaults.
    init(
        fileSystem: FileSystemProtocol,
        workspace: WorkspaceProtocol,
        finder: FinderTrashProtocol,
        resolver: UninstallTargetResolver,
        library: UserLibrary,
        finderHandOffEnabled: Bool = UninstallPolicy.finderHandOffEnabled,
        quitTimeout: Duration = UninstallPolicy.quitTimeout,
        quitPollInterval: Duration = UninstallPolicy.quitPollInterval
    ) {
        self.fileSystem = fileSystem
        self.workspace = workspace
        self.finder = finder
        self.resolver = resolver
        self.library = library
        self.finderHandOffEnabled = finderHandOffEnabled
        self.quitTimeout = quitTimeout
        self.quitPollInterval = quitPollInterval
    }

    /// Returns one result per item: the app first, then the ticked items in request order.
    func run(_ request: UninstallRequest) async -> [UninstallItemResult] {
        // Checked before the quit request too, so an app that is no longer the confirmed one is never asked to quit.
        guard await targetStillMatches(request.target) else {
            return refuseAll(request, reason: .targetChanged)
        }
        switch await quitApp(at: request.target.bundleURL) {
        case .quit:
            break
        case .stillRunning:
            return refuseAll(request, reason: .appStillRunning)
        }
        guard await targetStillMatches(request.target) else {
            return refuseAll(request, reason: .targetChanged)
        }

        let appOutcome = await moveApp(request.target)
        var results = [UninstallItemResult(url: request.target.bundleURL, isApp: true, outcome: appOutcome)]
        guard case .moved = appOutcome else {
            results += request.items.map { UninstallItemResult(url: $0.url, isApp: false, outcome: .notMoved(.appDidNotMove)) }
            logFailures(results)
            return results
        }
        for item in request.items {
            await results.append(UninstallItemResult(url: item.url, isApp: false, outcome: moveRelated(item)))
        }
        logFailures(results)
        return results
    }

    // MARK: - Steps

    private enum QuitResult { case quit, stillRunning }

    /// Asks the app to quit and waits a bounded time. Only the timeout decides, because an app that
    /// answers "no" may still be closing a document. It never forces a quit: unsaved work is not ours
    /// to discard. The sheet never cancels a move, so a cancelled wait can only come from outside; it
    /// counts as an app that did not quit, and nothing moves.
    private func quitApp(at bundleURL: URL) async -> QuitResult {
        let running = workspace.runningApplications(atBundleURL: bundleURL).filter { !$0.isTerminated }
        guard !running.isEmpty else { return .quit }
        for application in running {
            _ = application.terminate()
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: quitTimeout)
        while running.contains(where: { !$0.isTerminated }) {
            guard clock.now < deadline else { return .stillRunning }
            do {
                try await Task.sleep(for: quitPollInterval)
            } catch {
                return .stillRunning
            }
        }
        return .quit
    }

    /// The sheet may have been open for a long time, so the app is judged again: a swapped bundle or
    /// a signature that no longer matches means the person confirmed something else. It runs off the
    /// main actor because it reads the bundle and checks its signature.
    private func targetStillMatches(_ target: UninstallTarget) async -> Bool {
        let resolver = resolver
        return await Task.detached { Self.resolvedTargetMatches(target, using: resolver) }.value
    }

    private nonisolated static func resolvedTargetMatches(
        _ target: UninstallTarget, using resolver: UninstallTargetResolver
    ) -> Bool {
        let result = resolver.resolve(bundlePath: target.bundleURL.path)
        guard case let .success(current) = result, current.bundleID == target.bundleID else { return false }
        return !(target.identityConfirmed && !current.identityConfirmed)
    }

    private func moveApp(_ target: UninstallTarget) async -> UninstallItemResult.Outcome {
        let fileSystem = fileSystem
        let url = target.bundleURL
        let outcome = await Task.detached { Self.trashApp(url, using: fileSystem) }.value
        guard finderHandOffEnabled, outcome == .notMoved(.permissionDenied) else { return outcome }
        return await moveThroughFinder(target)
    }

    /// Finder shows the administrator prompt, so SweetMX never handles a password. Because Finder
    /// follows symlinks in the path, every component and the resolved bundle identity are checked
    /// again right before the request, and the app must really be gone afterwards: a "moved" answer
    /// alone is not trusted with the person's data.
    private func moveThroughFinder(_ target: UninstallTarget) async -> UninstallItemResult.Outcome {
        let fileSystem = fileSystem
        let resolver = resolver
        let url = target.bundleURL
        if let reason = await Task.detached(operation: {
            Self.verifyAppForFinder(target, resolver: resolver, fileSystem: fileSystem)
        }).value {
            return .notMoved(reason)
        }
        switch await finder.moveToTrash(url, timeout: UninstallPolicy.finderTrashTimeout) {
        case .moved:
            let stillThere = await Task.detached {
                fileSystem.fileExists(atPath: url.path) || fileSystem.isSymbolicLink(at: url)
            }.value
            if stillThere {
                return .notMoved(.other(domain: Self.stillPresentDomain, code: Self.stillPresentCode))
            }
            return .moved(to: nil)
        case .cancelled:
            return .notMoved(.finderCancelled)
        case .consentRefused:
            return .notMoved(.finderConsentRefused)
        case .timedOut:
            return .notMoved(.finderTimedOut)
        case let .failed(code):
            return .notMoved(.other(domain: Self.finderErrorDomain, code: code))
        }
    }

    /// Runs the pre-Finder resolution and link checks in one off-main-actor pass: first verifies the
    /// target URL shape, resolves the bundle (which checks links before reading metadata and validates
    /// identity and signature), and then re-checks links right before dispatching the Apple Event.
    private nonisolated static func verifyAppForFinder(
        _ target: UninstallTarget, resolver: UninstallTargetResolver, fileSystem: FileSystemProtocol
    ) -> UninstallItemResult.Reason? {
        let url = target.bundleURL
        guard url.isLocalAbsoluteFileURL, url.path == url.standardizedFileURL.path else {
            return .targetChanged
        }
        switch resolver.resolve(bundlePath: url.path) {
        case .failure(.symlinkedApp):
            return .becameSymlink
        case .failure(.notAnApplication) where !fileSystem.fileExists(atPath: url.path):
            return .missing
        case .failure:
            return .targetChanged
        case let .success(current):
            guard current.bundleID == target.bundleID,
                  !(target.identityConfirmed && !current.identityConfirmed)
            else {
                return .targetChanged
            }
            return verifyAppLinksAndExistence(url, using: fileSystem)
        }
    }

    private func moveRelated(_ item: RelatedItem) async -> UninstallItemResult.Outcome {
        if let lock = item.lock {
            // A locked row must never reach the executor; reaching it is a bug in the caller. The
            // result below is logged once with the others, so this path adds no second line.
            return .notMoved(lock == .protectedByMacOS ? .protectedByMacOS : .targetChanged)
        }
        let fileSystem = fileSystem
        let library = library
        let url = item.url
        return await Task.detached { Self.recheckAndTrash(url, in: library, using: fileSystem) }.value
    }

    // MARK: - File work (runs off the main actor)

    /// Re-checks one item right before the move, because the folders around it may have changed since
    /// the scan. A real file system resolves every component of a path, so comparing resolved parents
    /// proves nothing; instead every folder from `~/Library` down must itself not be a link, and the
    /// fully resolved item must still lie inside the resolved Library.
    private nonisolated static func recheckAndTrash(
        _ url: URL, in library: UserLibrary, using fileSystem: FileSystemProtocol
    ) -> UninstallItemResult.Outcome {
        guard url.path == url.standardizedFileURL.path, library.contains(url) else { return .notMoved(.targetChanged) }
        if fileSystem.hasSymbolicLinkComponent(at: url, startingAtComponentCount: library.root.pathComponents.count) {
            return .notMoved(.becameSymlink)
        }
        guard library.resolvingSymlinks(using: fileSystem).components(of: fileSystem.resolvingSymlinks(url)) != nil else {
            return .notMoved(.becameSymlink)
        }
        guard fileSystem.fileExists(atPath: url.path) else { return .notMoved(.missing) }
        return trash(url, using: fileSystem)
    }

    /// A link anywhere along the app's path could point the move at something else, so the app and
    /// every ancestor folder are checked right before the move.
    private nonisolated static func trashApp(_ url: URL, using fileSystem: FileSystemProtocol) -> UninstallItemResult.Outcome {
        guard url.isLocalAbsoluteFileURL, url.path == url.standardizedFileURL.path else {
            return .notMoved(.targetChanged)
        }
        if let reason = verifyAppLinksAndExistence(url, using: fileSystem) {
            return .notMoved(reason)
        }
        return trash(url, using: fileSystem)
    }

    /// Fails closed if the app or any folder above it is a symbolic link, if resolving links redirects
    /// elsewhere, or if the app is gone.
    private nonisolated static func verifyAppLinksAndExistence(
        _ url: URL, using fileSystem: FileSystemProtocol
    ) -> UninstallItemResult.Reason? {
        if fileSystem.hasSymbolicLinkComponent(at: url, allowingSealedRootLinks: true) {
            return .becameSymlink
        }
        guard fileSystem.resolvesInPlace(url) else {
            return .becameSymlink
        }
        guard fileSystem.fileExists(atPath: url.path) else {
            return .missing
        }
        return nil
    }

    /// The single removal call of the flow. Callers verify path safety and existence immediately before
    /// invoking it. It is a Trash move, so nothing is deleted for good.
    private nonisolated static func trash(_ url: URL, using fileSystem: FileSystemProtocol) -> UninstallItemResult.Outcome {
        do {
            return try .moved(to: fileSystem.trashItem(at: url))
        } catch {
            return .notMoved(reason(for: error))
        }
    }

    /// Only a Cocoa "no permission" error (also when wrapped) means an administrator could help.
    private nonisolated static func reason(for error: Error) -> UninstallItemResult.Reason {
        let nsError = error as NSError
        let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
        for candidate in [nsError, underlying].compactMap(\.self) where candidate.domain == NSCocoaErrorDomain {
            if candidate.code == permissionCode {
                return .permissionDenied
            }
        }
        if nsError.domain == NSCocoaErrorDomain, noSuchFileCodes.contains(nsError.code) {
            return .missing
        }
        return .other(domain: nsError.domain, code: nsError.code)
    }

    // MARK: - Reporting

    private func refuseAll(_ request: UninstallRequest, reason: UninstallItemResult.Reason) -> [UninstallItemResult] {
        let app = UninstallItemResult(url: request.target.bundleURL, isApp: true, outcome: .notMoved(reason))
        let items = request.items.map { UninstallItemResult(url: $0.url, isApp: false, outcome: .notMoved(reason)) }
        let results = [app] + items
        logFailures(results)
        return results
    }

    /// One error line per failure, with the operation and the system's code but never file contents.
    private func logFailures(_ results: [UninstallItemResult]) {
        for result in results {
            guard case let .notMoved(reason) = result.outcome else { continue }
            let operation = result.isApp ? "move app to Trash" : "move item to Trash"
            Self.logger.error("Uninstall not moved: operation=\(operation, privacy: .public) path=\(result.url.path, privacy: .private) reason=\(String(describing: reason), privacy: .public)")
        }
    }
}
