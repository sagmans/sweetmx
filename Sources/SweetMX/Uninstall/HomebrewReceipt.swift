// Homebrew Caskroom receipt discovery, symlink ownership verification, and cleanup-path sanitization.
//
// Shared by app uninstall (to list cask `zap` paths safely) and update install-source detection
// (to emit validated `brew upgrade --cask` guidance) so Caskroom parsing has a single owner.

import Foundation

/// What Homebrew recorded when it installed an app, used to find leftovers that no bundle ID or
/// name rule would catch.
///
/// Homebrew's own cleanup list is the most precise source for a cask app, but the receipt is
/// untrusted input, so every path is cut down to plain folders inside the user's Library before the
/// scanner sees it.
nonisolated struct HomebrewReceipt: Equatable, Sendable {
    /// Validated cask identifier (`[a-z0-9]` followed by `[a-z0-9@+._-]`), safe to show in `brew` commands.
    let token: String
    /// Already limited to the user's Library, free of wildcards and parent references.
    let cleanupPaths: [URL]

    /// Standard Apple Silicon and Intel Homebrew Caskroom locations checked for install receipts.
    static let caskroomRoots = ["/opt/homebrew/Caskroom", "/usr/local/Caskroom"]
    private static let metadataFolder = ".metadata"
    private static let receiptFile = "INSTALL_RECEIPT.json"
    /// Real receipts are a few KB; the bound stops a crafted file from exhausting memory.
    private static let receiptMaxBytes = 1_048_576
    /// A Caskroom holds one folder per installed cask; the bound stops a crafted folder from stalling the scan.
    private static let caskroomListLimit = 5000
    private static let tokenStart = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789")
    private static let tokenBody = tokenStart.union(CharacterSet(charactersIn: "@+._-"))
    private static let artifactKeys = ["uninstall_artifacts", "artifacts"]
    private static let appKey = "app"
    private static let zapKey = "zap"
    private static let cleanupKeys = ["trash", "delete", "rmdir"]
    private static let homePrefix = "~/" + UserLibrary.folderName + "/"
    private static let pathSeparator: Character = "/"
    /// Dot segments and shell globs are rejected because receipts are untrusted and never expanded.
    private static let forbiddenComponents: Set<String> = ["..", "."]
    private static let globCharacters = CharacterSet(charactersIn: "*?[]{}")

    /// Only `find` builds a receipt, so no caller can pass one whose link to the installed copy was
    /// never checked.
    private init(token: String, cleanupPaths: [URL]) {
        self.token = token
        self.cleanupPaths = cleanupPaths
    }

    /// Nil unless exactly one cask receipt names this app and the Caskroom holds a link that resolves
    /// to this very copy, so a same-named app elsewhere never inherits another install's cleanup list.
    /// `library` is the scan's own value, so cleanup paths and scan paths share one spelling.
    static func find(for target: UninstallTarget, library: UserLibrary, fileSystem: FileSystemProtocol) -> HomebrewReceipt? {
        findSingleMatch(forBundleURL: target.bundleURL, caskroomRoots: caskroomRoots, fileSystem: fileSystem)
            .map { HomebrewReceipt(token: $0.token, cleanupPaths: cleanupPaths(in: $0.artifacts, library: library)) }
    }

    /// Returns the validated Homebrew cask token when exactly one Caskroom receipt names this
    /// bundle and links directly to it, or nil for non-Homebrew installs.
    static func findCaskToken(
        forBundleURL bundleURL: URL,
        caskroomRoots: [String] = Self.caskroomRoots,
        fileSystem: FileSystemProtocol
    ) -> String? {
        findSingleMatch(forBundleURL: bundleURL, caskroomRoots: caskroomRoots, fileSystem: fileSystem)?.token
    }

    /// Returns the sole matching cask token and artifacts, failing closed (`nil`) on ambiguity or
    /// when any token folder, metadata folder, or receipt file is a symbolic link.
    private static func findSingleMatch(
        forBundleURL bundleURL: URL,
        caskroomRoots: [String],
        fileSystem: FileSystemProtocol
    ) -> (token: String, artifacts: [[String: Any]])? {
        let appFileName = bundleURL.lastPathComponent
        var singleMatch: (token: String, artifacts: [[String: Any]])?
        for root in caskroomRoots {
            let rootURL = URL(fileURLWithPath: root)
            for entry in list(rootURL, fileSystem) {
                let token = entry.lastPathComponent
                guard isValid(token: token), !fileSystem.isSymbolicLink(at: entry),
                      linksToTarget(tokenFolder: entry, bundleURL: bundleURL, fileSystem: fileSystem)
                else { continue }
                let metadataURL = entry.appendingPathComponent(metadataFolder)
                let receiptURL = metadataURL.appendingPathComponent(receiptFile)
                guard !fileSystem.isSymbolicLink(at: metadataURL), !fileSystem.isSymbolicLink(at: receiptURL),
                      let data = fileSystem.readData(at: receiptURL, maxBytes: receiptMaxBytes),
                      let artifacts = parseArtifacts(from: data, appFileName: appFileName)
                else { continue }
                if singleMatch != nil {
                    return nil
                }
                singleMatch = (token, artifacts)
            }
        }
        return singleMatch
    }

    /// Missing or unreadable Caskroom folders yield empty so one absent prefix never blocks the other.
    private static func list(_ folder: URL, _ fileSystem: FileSystemProtocol) -> [URL] {
        (try? fileSystem.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: [], limit: caskroomListLimit
        )) ?? []
    }

    /// Homebrew leaves `<token>/<version>/<App>.app` as a link to the installed app, sometimes one
    /// folder deeper. That link is the only proof that this receipt belongs to this copy.
    private static func linksToTarget(tokenFolder: URL, bundleURL: URL, fileSystem: FileSystemProtocol) -> Bool {
        let appFileName = bundleURL.lastPathComponent
        let targetPath = fileSystem.resolvingSymlinks(bundleURL).standardizedFileURL.path
        func isLink(_ url: URL) -> Bool {
            url.lastPathComponent == appFileName && fileSystem.isSymbolicLink(at: url)
                && fileSystem.resolvingSymlinks(url).standardizedFileURL.path == targetPath
        }
        for version in list(tokenFolder, fileSystem)
            where version.lastPathComponent != metadataFolder && !fileSystem.isSymbolicLink(at: version)
        {
            for child in list(version, fileSystem) {
                if isLink(child) {
                    return true
                }
                guard !fileSystem.isSymbolicLink(at: child) else { continue }
                if list(child, fileSystem).contains(where: isLink) {
                    return true
                }
            }
        }
        return false
    }

    /// Anything outside the set is refused, including a trailing newline that a `$` pattern lets pass.
    private static func isValid(token: String) -> Bool {
        guard let first = token.unicodeScalars.first, tokenStart.contains(first) else { return false }
        return token.unicodeScalars.allSatisfy(tokenBody.contains)
    }

    /// Wrong types are skipped rather than trusted, so a hostile receipt can only yield fewer paths.
    private static func parseArtifacts(from data: Data, appFileName: String) -> [[String: Any]]? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let artifacts = artifactKeys.flatMap { (root[$0] as? [Any]) ?? [] }.compactMap { $0 as? [String: Any] }
        let namesTarget = artifacts.contains { artifact in
            strings(in: artifact[appKey]).contains { ($0 as NSString).lastPathComponent == appFileName }
        }
        return namesTarget ? artifacts : nil
    }

    /// Extracts deduplicated, Library-confined cleanup paths from Homebrew `zap` entries.
    private static func cleanupPaths(in artifacts: [[String: Any]], library: UserLibrary) -> [URL] {
        let zapEntries = artifacts.flatMap { artifact -> [[String: Any]] in
            guard let zap = artifact[zapKey] else { return [] }
            if let list = zap as? [Any] {
                return list.compactMap { $0 as? [String: Any] }
            }
            return (zap as? [String: Any]).map { [$0] } ?? []
        }
        var seen = Set<String>()
        return zapEntries
            .flatMap { entry in cleanupKeys.flatMap { strings(in: entry[$0]) } }
            .compactMap { libraryURL(from: $0, library: library) }
            .filter { seen.insert($0.path).inserted }
    }

    /// Homebrew accepts a single string or a list for most keys.
    private static func strings(in value: Any?) -> [String] {
        if let text = value as? String {
            return [text]
        }
        return (value as? [Any])?.compactMap { $0 as? String } ?? []
    }

    /// A path with fewer parts than the Library's minimum depth would name a whole shared folder such
    /// as Caches, so it is dropped here as well as at the move.
    private static func libraryURL(from path: String, library: UserLibrary) -> URL? {
        guard path.hasPrefix(homePrefix), path.rangeOfCharacter(from: globCharacters) == nil else { return nil }
        let parts = path.dropFirst(homePrefix.count).split(separator: pathSeparator, omittingEmptySubsequences: false)
        guard parts.count >= UserLibrary.minimumDepth,
              parts.allSatisfy({ !$0.isEmpty && !forbiddenComponents.contains(String($0)) })
        else { return nil }
        // The hint keeps URL building from reading the disk, so a guarded path stays unread.
        return parts.reduce(library.root) { $0.appendingPathComponent(String($1), isDirectory: false) }
    }
}
