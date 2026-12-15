// Off-main-actor bundle resolution, Homebrew receipt lookup, related-item scanning, and size reads.
//
// Extracted from `UI/UninstallSheetModel` so the presentation model stays pure UI state and all
// disk-bound uninstall inspection steps live in `Uninstall/` with a single cancellation-checked entry.

import Foundation

/// Runs uninstall target resolution and Library inspection on the global concurrent executor.
enum UninstallInspection {
    /// Result of resolving and inspecting an app bundle; plain values so it crosses back to MainActor.
    nonisolated enum Outcome: Sendable {
        case refused(UninstallRefusal)
        case ready(target: UninstallTarget, appSize: Int64?, items: [RelatedItem], notices: [UninstallNotice])
    }

    /// Resolves the app bundle and verifies its code identity off the main actor.
    @concurrent
    static func resolve(
        path: String,
        resolver: UninstallTargetResolver
    ) async throws -> Result<UninstallTarget, UninstallRefusal> {
        try Task.checkCancellation()
        return resolver.resolve(bundlePath: path)
    }

    /// Runs every Library and bundle size read for one confirmed target off the main actor, stopping
    /// between steps if the caller cancels (such as when the user closes the sheet early).
    @concurrent
    static func inspect(
        _ target: UninstallTarget,
        library: UserLibrary,
        fileSystem: FileSystemProtocol,
        installedApps: [ApplicationInfo]?,
        registeredCopies: [URL]
    ) async throws -> Outcome {
        try Task.checkCancellation()
        let homebrew = HomebrewReceipt.find(for: target, library: library, fileSystem: fileSystem)
        let items = RelatedItemScanner(fileSystem: fileSystem, library: library).scan(
            target,
            installedApps: installedApps,
            registeredCopies: registeredCopies,
            homebrew: homebrew
        )
        try Task.checkCancellation()
        let notices = UninstallNotice.notices(for: target, homebrew: homebrew, fileSystem: fileSystem)
        try Task.checkCancellation()
        let size = fileSystem.allocatedSize(at: target.bundleURL, limit: RelatedItemScanner.sizeEntryLimit)
        return .ready(target: target, appSize: size, items: items, notices: notices)
    }
}
