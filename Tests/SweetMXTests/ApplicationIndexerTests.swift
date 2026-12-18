// Unit tests for `ApplicationIndexer` scan roots, bundle filtering, deduplication, and rescanning.

@testable import SweetMX
import XCTest

/// Unit tests covering `ApplicationIndexer` scan roots, bundle validation, deduplication, rescan
/// lifecycle, and direct name search using scripted mock scan roots.
///
/// `@MainActor` is explicit because `SweetMXTests` disables default main-actor isolation.
@MainActor
final class ApplicationIndexerTests: XCTestCase {
    private var mockFileSystem: MockFileSystem!

    override func setUp() async throws {
        try await super.setUp()
        mockFileSystem = MockFileSystem()
    }

    override func tearDown() async throws {
        mockFileSystem = nil
        try await super.tearDown()
    }

    // MARK: - Scanning Finds .app Bundles

    func testScanningFindsAppBundlesInDirectory() {
        AppDirectoryFixture.setOnlyApplications(apps: ["Safari", "Mail", "Finder"], in: mockFileSystem)

        let indexer = ApplicationIndexer(fileSystem: mockFileSystem)

        let apps = indexer.allApplications
        XCTAssertEqual(apps.count, 3, "Should find exactly 3 applications")
        XCTAssertEqual(apps.map(\.name).sorted(), ["Finder", "Mail", "Safari"], "Should find Safari, Mail, and Finder")
    }

    func testScanningFindsAppsInSystemApplications() {
        AppDirectoryFixture.setOnlyApplications(
            at: AppDirectoryFixture.systemApplicationsURL,
            apps: ["Calculator", "Notes"],
            in: mockFileSystem
        )

        let indexer = ApplicationIndexer(fileSystem: mockFileSystem)

        let apps = indexer.allApplications
        XCTAssertEqual(apps.count, 2, "Should find 2 applications from System/Applications")
        XCTAssertEqual(apps.map(\.name).sorted(), ["Calculator", "Notes"])
    }

    // MARK: - Scanning Skips Non-.app Items

    func testScanningSkipsNonAppItems() {
        let appsDir = AppDirectoryFixture.applicationsURL
        let validApp = appsDir.appendingPathComponent("Safari.app")
        let regularFile = appsDir.appendingPathComponent("readme.txt")
        let otherBundle = appsDir.appendingPathComponent("Something.framework")
        let folderNotApp = appsDir.appendingPathComponent("Utilities")

        mockFileSystem.addDirectory(at: appsDir, contents: [validApp, regularFile, otherBundle, folderNotApp])
        mockFileSystem.addFile(at: validApp.path, isDirectory: true)
        mockFileSystem.addFile(at: regularFile.path, isDirectory: false)
        mockFileSystem.addFile(at: otherBundle.path, isDirectory: true)
        mockFileSystem.addFile(at: folderNotApp.path, isDirectory: true)
        AppDirectoryFixture.disableOtherRoots(keeping: [AppDirectoryFixture.Path.applications], in: mockFileSystem)

        let indexer = ApplicationIndexer(fileSystem: mockFileSystem)

        let apps = indexer.allApplications
        XCTAssertEqual(apps.count, 1, "Should find only 1 application (.app bundle)")
        XCTAssertEqual(apps.first?.name, "Safari", "Only Safari.app should be indexed")
    }

    func testScanningSkipsRegularFilesWithAppExtension() {
        let appsDir = AppDirectoryFixture.applicationsURL
        let fakeApp = appsDir.appendingPathComponent("FakeApp.app")
        let realApp = appsDir.appendingPathComponent("RealApp.app")

        mockFileSystem.addDirectory(at: appsDir, contents: [fakeApp, realApp])
        mockFileSystem.addFile(at: fakeApp.path, isDirectory: false)
        mockFileSystem.addFile(at: realApp.path, isDirectory: true)
        AppDirectoryFixture.disableOtherRoots(keeping: [AppDirectoryFixture.Path.applications], in: mockFileSystem)

        let indexer = ApplicationIndexer(fileSystem: mockFileSystem)

        let apps = indexer.allApplications
        XCTAssertEqual(apps.count, 1, "Should find only 1 application (real bundle)")
        XCTAssertEqual(apps.first?.name, "RealApp")
    }

    // MARK: - Scanning Skips Hidden Files

    func testScanningSkipsHiddenFiles() {
        // The mock mirrors FileManager's `.skipsHiddenFiles` result by returning only visible bundles.
        AppDirectoryFixture.setOnlyApplications(apps: ["VisibleApp"], in: mockFileSystem)

        let indexer = ApplicationIndexer(fileSystem: mockFileSystem)

        let apps = indexer.allApplications
        XCTAssertEqual(apps.count, 1, "Should find only visible applications")
        XCTAssertEqual(apps.first?.name, "VisibleApp")
        XCTAssertTrue(mockFileSystem.contentsOfDirectoryCalls.count > 0, "Should have called contentsOfDirectory")
    }

    // MARK: - Missing Directories and Errors

    func testScanningHandlesMissingDirectoriesGracefully() {
        AppDirectoryFixture.disableAllRoots(in: mockFileSystem)

        let indexer = ApplicationIndexer(fileSystem: mockFileSystem)

        XCTAssertEqual(indexer.allApplications.count, 0, "Should handle missing directories gracefully with zero apps")
    }

    func testScanningHandlesPartiallyMissingDirectories() {
        AppDirectoryFixture.setOnlyApplications(apps: ["Safari"], in: mockFileSystem)

        let indexer = ApplicationIndexer(fileSystem: mockFileSystem)

        let apps = indexer.allApplications
        XCTAssertEqual(apps.count, 1, "Should find apps from existing directory only")
        XCTAssertEqual(apps.first?.name, "Safari")
    }

    func testScanningHandlesDirectoryEnumerationError() {
        mockFileSystem.addFile(at: AppDirectoryFixture.Path.applications, isDirectory: true)
        mockFileSystem.contentsOfDirectoryError = NSError(domain: "TestError", code: 1, userInfo: nil)
        AppDirectoryFixture.disableOtherRoots(keeping: [AppDirectoryFixture.Path.applications], in: mockFileSystem)

        let indexer = ApplicationIndexer(fileSystem: mockFileSystem)

        XCTAssertEqual(indexer.allApplications.count, 0, "Should handle directory enumeration errors gracefully")
    }

    // MARK: - Duplicate Detection

    func testDuplicateDetectionBySamePath() {
        let appsDir = AppDirectoryFixture.applicationsURL
        let safari = appsDir.appendingPathComponent("Safari.app")
        mockFileSystem.addDirectory(at: appsDir, contents: [safari, safari])
        mockFileSystem.addFile(at: safari.path, isDirectory: true)
        AppDirectoryFixture.disableOtherRoots(keeping: [AppDirectoryFixture.Path.applications], in: mockFileSystem)

        let indexer = ApplicationIndexer(fileSystem: mockFileSystem)

        let apps = indexer.allApplications
        XCTAssertEqual(apps.count, 1, "Duplicate paths should not be added twice")
        XCTAssertEqual(apps.first?.name, "Safari")
    }

    func testDuplicateDetectionAcrossSearchPaths() {
        AppDirectoryFixture.populateDirectory(at: AppDirectoryFixture.applicationsURL, withApps: ["Safari"], in: mockFileSystem)
        AppDirectoryFixture.populateDirectory(at: AppDirectoryFixture.systemApplicationsURL, withApps: ["Safari"], in: mockFileSystem)
        AppDirectoryFixture.disableOtherRoots(
            keeping: [AppDirectoryFixture.Path.applications, AppDirectoryFixture.Path.systemApplications],
            in: mockFileSystem
        )

        let indexer = ApplicationIndexer(fileSystem: mockFileSystem)

        let safariApps = indexer.allApplications.filter { $0.name == "Safari" }
        XCTAssertEqual(safariApps.count, 2, "Same app name at different paths should both be indexed")
        XCTAssertEqual(Set(safariApps.map(\.bundlePath)).count, 2, "Bundle paths should be different")
    }

    // MARK: - App Name Extraction

    func testAppNameExtractionFromBundlePath() {
        AppDirectoryFixture.setOnlyApplications(apps: ["Safari"], in: mockFileSystem)

        let indexer = ApplicationIndexer(fileSystem: mockFileSystem)

        let apps = indexer.allApplications
        XCTAssertEqual(apps.first?.name, "Safari", "Should extract 'Safari' from 'Safari.app'")
        XCTAssertEqual(apps.first?.bundlePath, "/Applications/Safari.app", "Bundle path should be full path")
    }

    func testAppNameExtractionWithSpaces() {
        AppDirectoryFixture.setOnlyApplications(apps: ["App Store", "Photo Booth"], in: mockFileSystem)

        let indexer = ApplicationIndexer(fileSystem: mockFileSystem)

        XCTAssertEqual(indexer.allApplications.map(\.name).sorted(), ["App Store", "Photo Booth"], "Should preserve spaces in app names")
    }

    func testAppNameExtractionWithSpecialCharacters() {
        AppDirectoryFixture.setOnlyApplications(apps: ["My-App", "Test_App"], in: mockFileSystem)

        let indexer = ApplicationIndexer(fileSystem: mockFileSystem)

        XCTAssertEqual(indexer.allApplications.map(\.name).sorted(), ["My-App", "Test_App"], "Should preserve special characters in app names")
    }

    // MARK: - Multiple Search Paths

    func testMultipleSearchPathsAreAllScanned() {
        let userAppsDir = AppDirectoryFixture.userApplicationsURL(in: mockFileSystem)
        AppDirectoryFixture.populateDirectory(at: AppDirectoryFixture.systemApplicationsURL, withApps: ["Calculator"], in: mockFileSystem)
        AppDirectoryFixture.populateDirectory(at: AppDirectoryFixture.applicationsURL, withApps: ["Safari"], in: mockFileSystem)
        AppDirectoryFixture.populateDirectory(at: userAppsDir, withApps: ["CustomApp"], in: mockFileSystem)

        let indexer = ApplicationIndexer(fileSystem: mockFileSystem)

        let apps = indexer.allApplications
        XCTAssertEqual(apps.count, 3, "Should find apps from all search paths")
        XCTAssertEqual(apps.map(\.name).sorted(), ["Calculator", "CustomApp", "Safari"], "Should include apps from all directories")
    }

    func testSearchPathOrder() {
        let userAppsDir = AppDirectoryFixture.userApplicationsURL(in: mockFileSystem)
        AppDirectoryFixture.populateDirectory(at: AppDirectoryFixture.systemApplicationsURL, withApps: ["SystemApp"], in: mockFileSystem)
        AppDirectoryFixture.populateDirectory(at: AppDirectoryFixture.applicationsURL, withApps: ["MainApp"], in: mockFileSystem)
        AppDirectoryFixture.populateDirectory(at: userAppsDir, withApps: ["UserApp"], in: mockFileSystem)

        _ = ApplicationIndexer(fileSystem: mockFileSystem)

        let scannedPaths = mockFileSystem.contentsOfDirectoryCalls.map(\.path)
        XCTAssertTrue(scannedPaths.contains(AppDirectoryFixture.Path.systemApplications), "Should scan /System/Applications")
        XCTAssertTrue(scannedPaths.contains(AppDirectoryFixture.Path.applications), "Should scan /Applications")
        XCTAssertTrue(scannedPaths.contains(userAppsDir.path), "Should scan user Applications")
    }

    // MARK: - Rescan Functionality

    func testRescanUpdatesApplicationList() {
        AppDirectoryFixture.setOnlyApplications(apps: ["Safari"], in: mockFileSystem)

        let indexer = ApplicationIndexer(fileSystem: mockFileSystem)
        XCTAssertEqual(indexer.allApplications.count, 1)

        AppDirectoryFixture.populateDirectory(at: AppDirectoryFixture.applicationsURL, withApps: ["Safari", "Mail"], in: mockFileSystem)
        indexer.scanForApplications()

        let apps = indexer.allApplications
        XCTAssertEqual(apps.count, 2, "Rescan should find newly added apps")
        XCTAssertEqual(apps.map(\.name).sorted(), ["Mail", "Safari"])
    }

    func testRescanClearsOldApps() {
        AppDirectoryFixture.setOnlyApplications(apps: ["Safari", "Mail"], in: mockFileSystem)

        let indexer = ApplicationIndexer(fileSystem: mockFileSystem)
        XCTAssertEqual(indexer.allApplications.count, 2)

        mockFileSystem.directoryContents[AppDirectoryFixture.applicationsURL] = [
            AppDirectoryFixture.applicationsURL.appendingPathComponent("Safari.app"),
        ]
        indexer.scanForApplications()

        let apps = indexer.allApplications
        XCTAssertEqual(apps.count, 1, "Rescan should clear removed apps")
        XCTAssertEqual(apps.first?.name, "Safari")
    }

    // MARK: - searchApplications

    func testSearchApplicationsReturnsFilteredResults() {
        AppDirectoryFixture.setOnlyApplications(apps: ["Safari", "Mail", "Maps"], in: mockFileSystem)

        let indexer = ApplicationIndexer(fileSystem: mockFileSystem)
        let results = indexer.searchApplications(query: "Ma")

        XCTAssertEqual(results.count, 2, "Should find apps containing 'Ma'")
        XCTAssertEqual(results.map(\.name).sorted(), ["Mail", "Maps"])
    }

    func testSearchApplicationsEmptyQueryReturnsAll() {
        AppDirectoryFixture.setOnlyApplications(apps: ["Safari", "Mail"], in: mockFileSystem)

        let indexer = ApplicationIndexer(fileSystem: mockFileSystem)

        XCTAssertEqual(indexer.searchApplications(query: "").count, 2, "Empty query should return all apps")
    }

    func testSearchApplicationsCaseInsensitive() {
        AppDirectoryFixture.setOnlyApplications(apps: ["Safari"], in: mockFileSystem)

        let indexer = ApplicationIndexer(fileSystem: mockFileSystem)

        XCTAssertEqual(indexer.searchApplications(query: "safari").count, 1)
        XCTAssertEqual(indexer.searchApplications(query: "SAFARI").count, 1)
        XCTAssertEqual(indexer.searchApplications(query: "SaFaRi").count, 1)
    }

    func testSearchApplicationsResultsSorted() {
        AppDirectoryFixture.setOnlyApplications(apps: ["Zebra", "Apple", "Microsoft"], in: mockFileSystem)

        let indexer = ApplicationIndexer(fileSystem: mockFileSystem)
        let results = indexer.searchApplications(query: "")

        XCTAssertEqual(results.map(\.name), ["Apple", "Microsoft", "Zebra"], "Results should be alphabetically sorted")
    }
}
