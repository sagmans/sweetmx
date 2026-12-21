// Shared bundle layout constants and bounded Info.plist decoding for discovery and uninstall.
//
// Kept Foundation-only under `System/` so `SystemFileManager`, `ApplicationScanRoots`, and
// `UninstallTargetResolver` share one plist reader, size cap, and layout vocabulary without
// introducing dependency cycles or populating `NSBundle`'s permanent process cache.

import Foundation

/// Canonical directory layout names, `Info.plist` read limits, and bundle extension shared across
/// application scanning, FSEvents filtering, and uninstall resolution.
nonisolated enum BundleLayout {
    static let contentsDirectory = "Contents"
    static let macOSDirectory = "MacOS"
    static let infoPlistFile = "Info.plist"
    static let wrappedBundleLink = "WrappedBundle"
    static let wrapperDirectory = "Wrapper"
    static let applicationExtension = "app"
    static let infoPlistComponents = [contentsDirectory, infoPlistFile]
    /// Real Info.plist files are a few KB; the bound stops a crafted bundle from exhausting memory.
    static let infoPlistMaxBytes = 1_048_576
}

/// Decoded application bundle metadata used to admit launchable apps without caching `NSBundle`.
nonisolated struct BundleInfo: Sendable {
    private enum ExecutableSpec: Sendable {
        case explicit(String)
        /// CoreFoundation falls back to the `.app` stem when `CFBundleExecutable` is absent or empty.
        case defaultToBundleStem
        case invalid
    }

    private enum PathRule {
        static let rootPrefix = "/"
        static let nulCharacter: Character = "\0"
    }

    let packageType: String?
    private let executableSpec: ExecutableSpec
    let isBackgroundOrUIElement: Bool

    init(plist: [String: Any]) {
        packageType = plist[BundlePlist.Key.packageType] as? String
        if let rawExecutable = plist[BundlePlist.Key.executable] {
            if let name = rawExecutable as? String {
                executableSpec = name.isEmpty ? .defaultToBundleStem : .explicit(name)
            } else {
                executableSpec = .invalid
            }
        } else {
            executableSpec = .defaultToBundleStem
        }
        isBackgroundOrUIElement = BundlePlist.isFlagEnabled(plist[BundlePlist.Key.backgroundOnly])
            || BundlePlist.isFlagEnabled(plist[BundlePlist.Key.uiElement])
    }

    /// Accepts `APPL` bundles universally and limits `XPC!` solely to user-facing apps on the
    /// SIP-sealed `/System/Applications/` volume (Apple ships `Passwords.app` with `XPC!`).
    func isAllowedApplication(bundleRootPath: String) -> Bool {
        if packageType == BundlePlist.applicationPackageType {
            return true
        }
        return packageType == BundlePlist.systemXPCPackageType
            && bundleRootPath.hasPrefix(BundlePlist.sealedSystemApplicationsPrefix)
            && !isBackgroundOrUIElement
    }

    /// Resolves the relative executable name inside the bundle, falling back to `defaultStem`
    /// when `CFBundleExecutable` is omitted and rejecting absolute or NUL-injected paths.
    func resolvedExecutableName(defaultStem: String) -> String? {
        let candidate: String
        switch executableSpec {
        case let .explicit(name):
            candidate = name
        case .defaultToBundleStem:
            candidate = defaultStem
        case .invalid:
            return nil
        }
        guard !candidate.isEmpty,
              !candidate.hasPrefix(PathRule.rootPrefix),
              !candidate.contains(PathRule.nulCharacter)
        else {
            return nil
        }
        return candidate
    }
}

/// Bounded `Info.plist` reader and fail-closed flag decoder shared by search and uninstall.
nonisolated enum BundlePlist {
    enum Key {
        static let packageType = "CFBundlePackageType"
        static let executable = "CFBundleExecutable"
        static let backgroundOnly = "LSBackgroundOnly"
        static let uiElement = "LSUIElement"
    }

    static let applicationPackageType = "APPL"
    static let systemXPCPackageType = "XPC!"
    static let sealedSystemApplicationsPrefix = "/System/Applications/"
    private static let falsyFlagStrings: Set<String> = ["0", "false", "no"]

    /// Decodes a dictionary plist from raw bytes, returning `nil` on malformed or non-dictionary payloads.
    static func decodeDictionary(from data: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any]
    }

    /// Reads and decodes a size-bounded `Info.plist` dictionary through `fileSystem`.
    static func readDictionary(at plistURL: URL, fileSystem: FileSystemProtocol) -> [String: Any]? {
        guard let data = fileSystem.readData(at: plistURL, maxBytes: BundleLayout.infoPlistMaxBytes) else {
            return nil
        }
        return decodeDictionary(from: data)
    }

    /// Evaluates Info.plist boolean, numeric, and string flags, failing closed to `true` on any
    /// unexpected non-nil value so malformed metadata never unlocks a background/helper bundle.
    static func isFlagEnabled(_ value: Any?) -> Bool {
        guard let value else { return false }
        if let boolValue = value as? Bool {
            return boolValue
        }
        if let numberValue = value as? NSNumber {
            return numberValue.boolValue
        }
        if let stringValue = value as? String {
            let normalized = stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !falsyFlagStrings.contains(normalized)
        }
        return true
    }
}
