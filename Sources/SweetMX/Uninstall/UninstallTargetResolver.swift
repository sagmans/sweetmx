// Single admission gate verifying uninstall target eligibility, code identity, and display-text safety.
//
// Downstream scanner and executor APIs accept only `UninstallTarget`, ensuring symlink, system,
// own-app, required-Apple, and bundle-ID checks cannot be bypassed by passing raw paths.

import Foundation

/// Decides whether an app may be removed and gathers the facts the later steps need.
///
/// It exists as one decision point so the refusal rules cannot be skipped by a caller: nothing
/// downstream accepts a path, only the `UninstallTarget` this returns. It reads only through the
/// injected seams, so tests never touch a real app.
nonisolated struct UninstallTargetResolver: Sendable {
    /// The system volume holds apps that macOS needs; the symlink-resolved path is compared so a
    /// path that merely looks like a user app cannot hide one. The match ignores case because the
    /// default volume format does. `/System/Volumes/Data/...` is refused on purpose: it is a safe
    /// false positive, since user apps never live there.
    private static let systemPathPrefix = "/system/"
    private static let applePrefix = "com.apple."
    /// Apple apps a person installed on purpose and may remove. Entries ending in a dot are prefixes.
    /// Only IDs confirmed on a real install or long public are listed; an unknown `com.apple.*`
    /// app stays protected because removing a required one can break the system. A listed ID is not
    /// tied to a signature, and that is acceptable: the removal only moves the user's own item to the
    /// Trash, and an unsigned or mismatching app gets every related file locked (`identityConfirmed`).
    private static let removableAppleIDs: [String] = [
        "com.apple.dt.",
        "com.apple.garageband10",
        "com.apple.iMovieApp",
        "com.apple.iWork.Keynote",
        "com.apple.iWork.Numbers",
        "com.apple.iWork.Pages",
    ]
    private static let infoPlistComponents = ["Contents", "Info.plist"]
    private static let displayNameKeys = ["CFBundleDisplayName", "CFBundleName"]
    private static let bundleIDKey = "CFBundleIdentifier"
    private static let bundleExtension = "app"
    private static let contentsFolder = "Contents"
    private static let rootPath = "/"
    /// The name appears in a confirmation prompt; the cap keeps a hostile name from filling it. It
    /// counts Unicode scalars, not characters, because one character can stack any number of
    /// combining marks and would slip past a character count.
    private static let displayNameMaxScalars = 120
    /// What every run of white space becomes. A scalar, so it is appended without a conversion that
    /// could fail.
    private static let nameSeparator: Unicode.Scalar = " "
    /// Characters that can hide or reorder text (controls, bidi overrides, zero-width marks, line breaks).
    private static let strippedCategories: Set<Unicode.GeneralCategory> = [
        .control, .format, .lineSeparator, .paragraphSeparator,
    ]
    /// Shown in place of a path component made solely of stripped hidden characters so the path never
    /// collapses into `//` and hides a real directory segment.
    private static let hiddenComponentPlaceholder = "\u{FFFD}"
    /// Real Info.plist files are a few KB; the bound stops a crafted bundle from exhausting memory.
    private static let infoPlistMaxBytes = 1_048_576
    /// Require at least two safe dot-separated segments so bundle IDs cannot collapse to plain names.
    private static let bundleIDSeparator: Character = "."
    private static let minimumBundleIDParts = 2
    private static let bundleIDPartCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"
    )

    private let fileSystem: FileSystemProtocol
    private let codeIdentity: CodeIdentityProtocol
    private let ownBundleID: String?

    /// `ownBundleID` is nil when SweetMX runs without a bundle (tests, `swift run`); then no app
    /// matches it.
    init(fileSystem: FileSystemProtocol, codeIdentity: CodeIdentityProtocol, ownBundleID: String?) {
        self.fileSystem = fileSystem
        self.codeIdentity = codeIdentity
        self.ownBundleID = ownBundleID
    }

    /// The path is normalized first so `..` or a trailing slash cannot hide a link, and the link
    /// check runs before any read because a link could make later checks look at a different app
    /// than the one the Trash move would hit.
    func resolve(bundlePath: String) -> Result<UninstallTarget, UninstallRefusal> {
        guard bundlePath.hasPrefix(Self.rootPath) else { return .failure(.notAnApplication) }
        let bundleURL = URL(fileURLWithPath: bundlePath).standardizedFileURL
        if fileSystem.hasSymbolicLinkComponent(at: bundleURL, allowingSealedRootLinks: true) {
            return .failure(.symlinkedApp)
        }
        if fileSystem.resolvingSymlinks(bundleURL).path.lowercased().hasPrefix(Self.systemPathPrefix) {
            return .failure(.systemApp)
        }
        if !fileSystem.resolvesInPlace(bundleURL) {
            return .failure(.symlinkedApp)
        }
        guard bundleURL.pathExtension.lowercased() == Self.bundleExtension, isDirectory(bundleURL) else {
            return .failure(.notAnApplication)
        }
        // A link inside the bundle could borrow another app's Info.plist and so its identity.
        let contentsURL = bundleURL.appendingPathComponent(Self.contentsFolder)
        let plistURL = Self.infoPlistComponents.reduce(bundleURL) { $0.appendingPathComponent($1) }
        if fileSystem.isSymbolicLink(at: contentsURL) || fileSystem.isSymbolicLink(at: plistURL) {
            return .failure(.symlinkedApp)
        }
        guard let info = Self.readInfo(of: bundleURL, fileSystem: fileSystem),
              let bundleID = info[Self.bundleIDKey] as? String,
              Self.isWellFormed(bundleID: bundleID)
        else { return .failure(.unreadableBundleID) }
        if let ownBundleID, bundleID == ownBundleID {
            return .failure(.sweetMXItself)
        }
        if isRequiredAppleApp(bundleID) {
            return .failure(.requiredAppleApp)
        }

        return .success(UninstallTarget(
            bundleURL: bundleURL,
            displayName: displayName(from: info, bundleURL: bundleURL),
            bundleID: bundleID,
            identityConfirmed: codeIdentity.signedIdentifier(at: bundleURL) == bundleID,
            needsFinder: !fileSystem.isWritableDirectory(at: bundleURL.deletingLastPathComponent())
        ))
    }

    /// A bundle ID becomes part of file names and match keys later, so only plain dotted
    /// identifiers pass; anything else could widen a match or escape a folder.
    static func isWellFormed(bundleID: String) -> Bool {
        let parts = bundleID.split(separator: bundleIDSeparator, omittingEmptySubsequences: false)
        guard parts.count >= minimumBundleIDParts else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.unicodeScalars.allSatisfy(bundleIDPartCharacters.contains)
        }
    }

    /// What the related-item scan learns about another installed app from one Info.plist read: its
    /// bundle ID and the names it calls itself. One reader keeps a single rule for what counts as a
    /// readable ID and for how a name is cleaned, so the scan compares like with like.
    struct ListedIdentity {
        /// Validated bundle ID, or `nil` when Info.plist is missing, unreadable, or malformed.
        let bundleID: String?
        /// Sanitized `CFBundleDisplayName` / `CFBundleName` values for shared-name comparisons.
        let names: [String]
    }

    /// An app whose Info.plist cannot be read has no ID and no names.
    static func listedIdentity(ofBundleAt bundleURL: URL, fileSystem: FileSystemProtocol) -> ListedIdentity {
        guard let info = readInfo(of: bundleURL, fileSystem: fileSystem) else {
            return ListedIdentity(bundleID: nil, names: [])
        }
        let id = (info[bundleIDKey] as? String).flatMap { isWellFormed(bundleID: $0) ? $0 : nil }
        let names = displayNameKeys.compactMap { info[$0] as? String }.map(sanitized).filter { !$0.isEmpty }
        return ListedIdentity(bundleID: id, names: names)
    }

    /// Reads a size-bounded dictionary `Info.plist`; non-dictionary or oversized plists return `nil`.
    private static func readInfo(of bundleURL: URL, fileSystem: FileSystemProtocol) -> [String: Any]? {
        let plistURL = Self.infoPlistComponents.reduce(bundleURL) { $0.appendingPathComponent($1) }
        guard let data = fileSystem.readData(at: plistURL, maxBytes: infoPlistMaxBytes) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any]
    }

    /// Fails closed on case variants: `com.apple.` is checked lowercased while the allowlist stays exact-case.
    private func isRequiredAppleApp(_ bundleID: String) -> Bool {
        guard bundleID.lowercased().hasPrefix(Self.applePrefix) else { return false }
        return !Self.removableAppleIDs.contains { entry in
            entry.hasSuffix(String(Self.bundleIDSeparator)) ? bundleID.hasPrefix(entry) : bundleID == entry
        }
    }

    /// Rejects regular files carrying an `.app` extension so only bundle directories proceed.
    private func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return fileSystem.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// Falls back from Info.plist display names to the filename stem and full filename so prompts never render blank.
    private func displayName(from info: [String: Any], bundleURL: URL) -> String {
        let candidates = Self.displayNameKeys.compactMap { info[$0] as? String }
            + [bundleURL.deletingPathExtension().lastPathComponent]
        for candidate in candidates {
            let name = Self.sanitized(candidate)
            if !name.isEmpty {
                return name
            }
        }
        return Self.sanitized(bundleURL.lastPathComponent)
    }

    /// One short, visible line: the name is shown where a person decides to remove an app. Shared with
    /// the sheets, which show file names before the target resolves and in the result list, so no name
    /// reaches the screen by another path.
    static func sanitized(_ name: String) -> String {
        var line = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                line.append(nameSeparator)
            } else if !strippedCategories.contains(scalar.properties.generalCategory) {
                line.append(scalar)
            }
        }
        let words = String(line).split(separator: Character(nameSeparator), omittingEmptySubsequences: true)
        let joined = words.joined(separator: String(nameSeparator))
        return String(String.UnicodeScalarView(joined.unicodeScalars.prefix(displayNameMaxScalars)))
    }

    /// Cleans one folder or file name for a shown path without altering valid spaces or truncating long
    /// names, so distinct paths (such as `Foo ` and `Foo`) never look identical in confirmation headers
    /// or help text. Only hidden, control and reordering characters are stripped; a non-empty component
    /// that becomes empty shows a replacement mark instead of collapsing into `//`.
    static func sanitizedPathComponent(_ component: String) -> String {
        guard !component.isEmpty else { return component }
        let cleaned = String(String.UnicodeScalarView(
            component.unicodeScalars.filter { !strippedCategories.contains($0.properties.generalCategory) }
        ))
        return cleaned.isEmpty ? hiddenComponentPlaceholder : cleaned
    }
}
