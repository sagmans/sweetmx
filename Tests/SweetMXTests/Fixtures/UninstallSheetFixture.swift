// Scripted uninstall sheet world shared by model tests and visual snapshot tests.

import Foundation
@testable import SweetMX
import XCTest

/// A scripted Mac with one removable app and the Library items the sheet tests need, shared by the
/// sheet model tests and the sheet snapshots so both describe the same world. Nothing here touches a
/// real app, Trash or home folder.
@MainActor
final class UninstallSheetFixture {
    enum Path {
        static let home = UninstallTestFixtures.Path.home
        static let library = UninstallTestFixtures.Path.library
        static let appFolder = UninstallTestFixtures.Path.appFolder
        static let app = "/Applications/Sample.app"
        static let bundleID = "com.example.sample"
        static let displayName = "Sample"
        static let bundleLibrary = "/Applications/Sample.app/Contents/Library"
        static let systemExtensions = "/Applications/Sample.app/Contents/Library/SystemExtensions"
        static let systemExtension = "/Applications/Sample.app/Contents/Library/SystemExtensions/com.example.sample.filter.systemextension"
        static let settings = "/Users/testuser/Library/Preferences/com.example.sample.plist"
        static let cache = "/Users/testuser/Library/Caches/com.example.sample"
        static let nameMatch = "/Users/testuser/Library/Application Support/Sample"
        static let container = "/Users/testuser/Library/Containers/com.example.sample"
        static let homebrewItem = "/Users/testuser/Library/WebKit/com.example.sample.helper"
        static let caskToken = "sample"
        static let appFileName = "Sample.app"
        static let homebrewZapPath = "~/Library/WebKit/com.example.sample.helper"
        static let homebrewZapTrashKey = "trash"
        /// Folders besides Preferences and Caches where the scan finds bundle ID items.
        static let extraBundleIDFolders = ["HTTPStorages", "WebKit", "Logs", "Application Support"]
        static let preferences = "Preferences"
        static let caches = "Caches"
        static let plistExtension = "plist"
        /// Matches the Docker vendor rule, so the sheet shows a vendor notice.
        static let vendorBundleID = "com.docker.sample"
    }

    enum Size {
        static let app: Int64 = 52_400_000
        static let settings: Int64 = 4096
        static let cache: Int64 = 82_000_000
        static let homebrewItem: Int64 = 1_200_000
    }

    /// Mutable box captured by the launcher's single `UninstallDependencies` closure so tests can
    /// switch index readiness after init without passing a second seam graph.
    private final class IndexState {
        var installedApps: [ApplicationInfo]? = [ApplicationInfo(name: Path.displayName, bundlePath: Path.app)]
    }

    private let indexState = IndexState()
    let fileSystem = MockFileSystem()
    let workspace = MockWorkspace()
    let identity = MockCodeIdentity()
    let finder = MockFinderTrash()
    let launcher: LauncherModel
    /// Key left unset so tests exercise the default-on behavior.
    let preferences = IsolatedPreferences()
    /// The target's bundle ID; the bundle ID items are named after it.
    let bundleID: String
    /// The app index; the target itself by default, as a loaded index lists it. Nil means no index.
    var installedApps: [ApplicationInfo]? {
        get { indexState.installedApps }
        set { indexState.installedApps = newValue }
    }

    /// Pinned so sizes read the same on every Mac.
    static let locale = Locale(identifier: "en_US")

    init(bundleID: String = Path.bundleID, finderHandOffEnabled: Bool = UninstallPolicy.finderHandOffEnabled) {
        self.bundleID = bundleID
        let state = indexState
        let apps = AppSearchModel(
            workspace: workspace,
            fileSystem: fileSystem,
            recents: RecentApplicationsStore(fileSystem: fileSystem)
        )
        let dependencies = UninstallDependencies(
            fileSystem: fileSystem,
            workspace: workspace,
            codeIdentity: identity,
            finder: finder,
            ownBundleID: nil,
            finderHandOffEnabled: finderHandOffEnabled,
            installedApps: { state.installedApps },
            locale: Self.locale
        )
        launcher = LauncherModel(
            apps: apps,
            clips: ClipboardModel(
                replay: ClipboardReplay(workspace: workspace, pasteboard: MockPasteboard(), eventSource: MockEventSource())
            ),
            uninstall: dependencies,
            uninstallSettings: preferences.uninstallSettings
        )
        fileSystem.writableDirectories.insert(Path.appFolder)
        fileSystem.addFile(at: Path.app, isDirectory: true)
        try? UninstallTestFixtures.installInfoPlist(at: Path.app, bundleID: bundleID, in: fileSystem)
        fileSystem.allocatedSizes[Path.app] = Size.app
        identity.setIdentifier(bundleID, forBundleAt: URL(fileURLWithPath: Path.app))
    }

    var appURL: URL {
        URL(fileURLWithPath: Path.app)
    }

    /// A sheet model on the presented launcher, loaded and ready, like the sheet after its scan.
    func loadedModel() async -> UninstallSheetModel {
        if !launcher.isPresented {
            launcher.show(mode: .applications)
        }
        let model = UninstallSheetModel(bundlePath: Path.app, launcher: launcher)
        model.start()
        await model.loadTask?.value
        return model
    }

    /// Populates settings, cache, a name match, and a locked container, then returns the loaded model.
    func fullModel() async -> UninstallSheetModel {
        addBundleIDItems()
        addNameMatch()
        addContainer()
        return await loadedModel()
    }

    // MARK: - World

    /// Lists an item in its folder too, because the scan finds bundle ID items by listing.
    func put(_ path: String, size: Int64?) {
        fileSystem.addFile(at: path, isDirectory: true)
        let parent = URL(fileURLWithPath: (path as NSString).deletingLastPathComponent)
        fileSystem.directoryContents[parent, default: []].append(URL(fileURLWithPath: path))
        if let size {
            fileSystem.allocatedSizes[path] = size
        }
    }

    /// Settings and a cache: two selectable bundle ID rows.
    func addBundleIDItems() {
        let library = URL(fileURLWithPath: Path.library)
        let settings = library.appendingPathComponent(Path.preferences)
            .appendingPathComponent(bundleID).appendingPathExtension(Path.plistExtension)
        put(settings.path, size: Size.settings)
        put(library.appendingPathComponent(Path.caches).appendingPathComponent(bundleID).path, size: Size.cache)
    }

    /// Every Library folder the scan reads by bundle ID, for a list longer than the sheet can show.
    func addEveryBundleIDItem() {
        addBundleIDItems()
        for folder in Path.extraBundleIDFolders {
            put(Path.library + "/" + folder + "/" + bundleID, size: Size.settings)
        }
    }

    /// A folder named like the app: selectable with the "Matched by name" mark, size unknown.
    func addNameMatch() {
        put(Path.nameMatch, size: nil)
    }

    /// The sandbox container, always locked. The scan sees it through one look that does not follow links.
    func addContainer() {
        fileSystem.itemKinds[Path.container] = .directory
    }

    /// A cask receipt whose cleanup list names a helper folder, which the scan lists as a locked
    /// Homebrew row because its name only extends the bundle ID.
    func addHomebrew() throws {
        let receipt = try UninstallTestFixtures.homebrewReceiptJSON(
            app: Path.appFileName,
            zap: [Path.homebrewZapTrashKey: [Path.homebrewZapPath]]
        )
        UninstallTestFixtures.installHomebrewReceipt(
            token: Path.caskToken,
            json: receipt,
            linkTarget: Path.app,
            app: Path.appFileName,
            in: fileSystem
        )
        put(Path.homebrewItem, size: Size.homebrewItem)
    }

    /// A bundle with a system extension, which blocks removal.
    func addSystemExtension() {
        fileSystem.itemKinds[Path.bundleLibrary] = .directory
        fileSystem.itemKinds[Path.systemExtensions] = .directory
        fileSystem.directoryContents[URL(fileURLWithPath: Path.systemExtensions)] = [URL(fileURLWithPath: Path.systemExtension)]
    }

    /// The account cannot write the app's folder, so only Finder could move it.
    func makeAppFolderReadOnly() {
        fileSystem.writableDirectories.remove(Path.appFolder)
    }
}

/// Shared XCTest setup and row-lookup harness for uninstall sheet test suites.
@MainActor
class UninstallSheetTestCase: XCTestCase {
    var world: UninstallSheetFixture!

    override static func setUp() {
        super.setUp()
        OverlayScrollBars.pin()
    }

    override func setUp() async throws {
        try await super.setUp()
        world = UninstallSheetFixture()
    }

    override func tearDown() async throws {
        world?.launcher.hide()
        world = nil
        try await super.tearDown()
    }

    /// Returns the row index matching `path` in `model`, failing the test if absent.
    func index(of path: String, in model: UninstallSheetModel) throws -> Int {
        try XCTUnwrap(model.rows.firstIndex { $0.item.url.path == path })
    }
}
