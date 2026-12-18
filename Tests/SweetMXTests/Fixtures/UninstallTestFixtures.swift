// Shared Info.plist, Homebrew Caskroom receipt, and scanner harness builders for uninstall suites.

import Foundation
@testable import SweetMX
import XCTest

/// Shared Info.plist, Homebrew Caskroom receipt, and harness builders used across
/// `RelatedItemScanner*Tests` and `UninstallExecutor*Tests` so uninstall test suites stay focused on
/// behavior rather than repeating filesystem scaffolding.
enum UninstallTestFixtures {
    enum Path {
        static let home = "/Users/testuser"
        static let library = "/Users/testuser/Library"
        static let appFolder = "/Applications"
        static let infoSuffix = "/Contents/Info.plist"
        static let caskroom = "/opt/homebrew/Caskroom"
        static let metadataFolder = ".metadata"
        static let receiptSuffix = ".metadata/INSTALL_RECEIPT.json"
    }

    private enum Key {
        static let bundleID = "CFBundleIdentifier"
        static let uninstallArtifacts = "uninstall_artifacts"
        static let app = "app"
        static let zap = "zap"
    }

    /// Scripts `Contents/Info.plist` for a bundle path on `fileSystem` so scanners and resolvers can
    /// read bundle metadata without touching disk.
    static func installInfoPlist(
        at bundlePath: String,
        bundleID: String,
        extraKeys: [String: String] = [:],
        in fileSystem: MockFileSystem
    ) throws {
        let info = extraKeys.merging([Key.bundleID: bundleID]) { $1 }
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        fileSystem.addFile(at: bundlePath + Path.infoSuffix, contents: data)
    }

    /// Builds a Homebrew `INSTALL_RECEIPT.json` document pairing an app artifact with a `zap` stanza.
    static func homebrewReceiptJSON(app: String, zap: Any) throws -> Data {
        let root: [String: Any] = [
            Key.uninstallArtifacts: [[Key.app: [app]], [Key.zap: [zap]]],
        ]
        return try JSONSerialization.data(withJSONObject: root)
    }

    /// Scripts the Caskroom layout Homebrew leaves: a receipt and, when `linkTarget` is set, a
    /// symlink `<token>/1.0/<app>` pointing at the installed copy.
    static func installHomebrewReceipt(
        token: String,
        json: Data,
        linkTarget: String?,
        app: String,
        in fileSystem: MockFileSystem
    ) {
        let root = URL(fileURLWithPath: Path.caskroom)
        let tokenURL = root.appendingPathComponent(token)
        fileSystem.directoryContents[root, default: []].append(tokenURL)
        fileSystem.fileContents["\(tokenURL.path)/\(Path.receiptSuffix)"] = json
        guard let linkTarget else { return }
        let versionURL = tokenURL.appendingPathComponent(RelatedItemScannerHarness.Default.version)
        let linkURL = versionURL.appendingPathComponent(app)
        fileSystem.directoryContents[tokenURL] = [tokenURL.appendingPathComponent(Path.metadataFolder), versionURL]
        fileSystem.directoryContents[versionURL] = [linkURL]
        fileSystem.symbolicLinks.insert(linkURL.path)
        fileSystem.resolvedPaths[linkURL.path] = URL(fileURLWithPath: linkTarget)
    }
}

/// Scripted scanner environment shared across matching, locking, and Homebrew scanner test suites.
final class RelatedItemScannerHarness {
    enum Default {
        static let bundlePath = "/Applications/Sample Pro.app"
        static let appFileName = "Sample Pro.app"
        static let bundleID = "com.x.app"
        static let displayName = "Sample Pro"
        static let otherBundleID = "com.y.other"
        static let token = "sample-pro"
        static let version = "1.0"
    }

    var fileSystem = MockFileSystem()

    var library: UserLibrary {
        UserLibrary(home: fileSystem.homeDirectoryForCurrentUser)
    }

    var scanner: RelatedItemScanner {
        RelatedItemScanner(fileSystem: fileSystem, library: library)
    }

    func reset() {
        fileSystem = MockFileSystem()
    }

    func target(
        name: String = Default.displayName,
        bundleID: String = Default.bundleID,
        path: String = Default.bundlePath,
        confirmed: Bool = true
    ) -> UninstallTarget {
        UninstallTarget(
            bundleURL: URL(fileURLWithPath: path),
            displayName: name,
            bundleID: bundleID,
            identityConfirmed: confirmed,
            needsFinder: false
        )
    }

    func lib(_ parts: String...) -> String {
        ([UninstallTestFixtures.Path.library] + parts).joined(separator: "/")
    }

    /// Adds the item and lists it in its parent folder, mirroring how real directories present entries.
    func put(_ path: String) {
        fileSystem.addFile(at: path, isDirectory: true)
        fileSystem.itemKinds[path] = .directory
        let url = URL(fileURLWithPath: path)
        let parent = URL(fileURLWithPath: (path as NSString).deletingLastPathComponent)
        fileSystem.directoryContents[parent, default: []].append(url)
    }

    func list(_ folder: String, _ names: [String]) {
        fileSystem.directoryContents[URL(fileURLWithPath: folder)] = names.map {
            URL(fileURLWithPath: folder).appendingPathComponent($0)
        }
    }

    func scan(
        _ target: UninstallTarget,
        others: [ApplicationInfo] = [],
        copies: [URL] = [],
        homebrew: HomebrewReceipt? = nil
    ) -> [RelatedItem] {
        // A loaded index always lists the target itself, so the scan treats the list as ready.
        let itself = ApplicationInfo(name: target.displayName, bundlePath: target.bundleURL.path)
        return scanner.scan(target, installedApps: [itself] + others, registeredCopies: copies, homebrew: homebrew)
    }

    func installOther(path: String, bundleID: String, plistNames: [String: String] = [:]) throws {
        try UninstallTestFixtures.installInfoPlist(at: path, bundleID: bundleID, extraKeys: plistNames, in: fileSystem)
    }

    /// Scripts an indexed app with the target's display name but another bundle ID.
    func installDifferentApp(name: String) throws -> ApplicationInfo {
        let path = "/Applications/Elsewhere/\(name).app"
        try installOther(path: path, bundleID: Default.otherBundleID)
        return ApplicationInfo(name: name, bundlePath: path)
    }

    func item(_ items: [RelatedItem], _ path: String) -> RelatedItem? {
        items.first { $0.url.path == path }
    }
}
