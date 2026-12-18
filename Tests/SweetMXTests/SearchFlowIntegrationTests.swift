// End-to-end integration tests for `ApplicationIndexer` feeding `SearchService` ranking and rescans.

@testable import SweetMX
import XCTest

/// Integration tests verifying `SearchService` works end-to-end with `ApplicationIndexer`:
/// scripted scan roots -> `ApplicationIndexer` -> `SearchService` -> ranked results.
@MainActor
final class SearchFlowIntegrationTests: XCTestCase {
    private var mockFileSystem: MockFileSystem!

    override func setUp() async throws {
        try await super.setUp()
        mockFileSystem = MockFileSystem()
    }

    override func tearDown() async throws {
        mockFileSystem = nil
        try await super.tearDown()
    }

    // MARK: - Helper Methods

    private func setMainApplications(_ appNames: [String]) {
        AppDirectoryFixture.setOnlyApplications(apps: appNames, in: mockFileSystem)
    }

    private func makePipeline() -> (indexer: ApplicationIndexer, searchService: SearchService) {
        let indexer = ApplicationIndexer(fileSystem: mockFileSystem)
        return (indexer, SearchService(indexer: indexer))
    }

    // MARK: - End-to-End Flow Tests

    func testEndToEndSearchFlow() {
        setMainApplications(["Safari", "Mail", "Music", "Finder"])
        let (_, searchService) = makePipeline()

        let results = searchService.search("Mail")

        XCTAssertFalse(results.isEmpty, "Should find Mail application")
        XCTAssertEqual(results.first?.application.name, "Mail", "Mail should be the first result")
    }

    func testEndToEndFlowWithMultipleDirectories() {
        let userApps = AppDirectoryFixture.userApplicationsURL(in: mockFileSystem)
        AppDirectoryFixture.populateDirectory(at: AppDirectoryFixture.systemApplicationsURL, withApps: ["Calculator", "Notes"], in: mockFileSystem)
        AppDirectoryFixture.populateDirectory(at: AppDirectoryFixture.applicationsURL, withApps: ["Safari", "Xcode"], in: mockFileSystem)
        AppDirectoryFixture.populateDirectory(at: userApps, withApps: ["CustomApp"], in: mockFileSystem)

        let (indexer, searchService) = makePipeline()

        XCTAssertEqual(indexer.allApplications.count, 5, "Should find 5 applications across all directories")
        XCTAssertFalse(searchService.search("Calculator").isEmpty, "Should find Calculator from system apps")
        XCTAssertFalse(searchService.search("Safari").isEmpty, "Should find Safari from main apps")
        XCTAssertFalse(searchService.search("Custom").isEmpty, "Should find CustomApp from user apps")
    }

    func testEndToEndFlowWithEmptyFileSystem() {
        AppDirectoryFixture.disableAllRoots(in: mockFileSystem)
        let (indexer, searchService) = makePipeline()

        XCTAssertTrue(indexer.allApplications.isEmpty, "Should have no applications indexed")
        XCTAssertTrue(searchService.search("anything").isEmpty, "Search should return empty for non-existent apps")
    }

    // MARK: - Search Returns Correct Applications from Indexed Set

    func testSearchReturnsCorrectApplicationsFromIndexedSet() {
        setMainApplications(["Safari", "Safari Technology Preview", "Mail", "Music"])
        let (_, searchService) = makePipeline()

        let results = searchService.search("Safari")

        XCTAssertEqual(results.count, 2, "Should find both Safari applications")
        let resultNames = results.map(\.application.name)
        XCTAssertTrue(resultNames.contains("Safari"), "Should include Safari")
        XCTAssertTrue(resultNames.contains("Safari Technology Preview"), "Should include Safari Technology Preview")
    }

    func testSearchOnlyReturnsMatchingApplications() {
        setMainApplications(["Safari", "Mail", "Music", "Finder", "Notes"])
        let (_, searchService) = makePipeline()

        let results = searchService.search("M")

        XCTAssertEqual(results.count, 2, "Should find only Mail and Music")
        let resultNames = results.map(\.application.name)
        XCTAssertTrue(resultNames.contains("Mail"), "Should include Mail")
        XCTAssertTrue(resultNames.contains("Music"), "Should include Music")
        XCTAssertFalse(resultNames.contains("Safari"), "Should not include Safari")
        XCTAssertFalse(resultNames.contains("Finder"), "Should not include Finder")
    }

    func testSearchExcludesNonMatchingApplications() {
        setMainApplications(["Xcode", "TextEdit", "Terminal"])
        let (_, searchService) = makePipeline()

        let results = searchService.search("Xcode")

        XCTAssertEqual(results.count, 1, "Should find only Xcode")
        XCTAssertEqual(results.first?.application.name, "Xcode")
    }

    // MARK: - Search Ranking Matches Expected Order

    func testSearchRankingExactMatchFirst() {
        setMainApplications(["Safari", "Safari Technology Preview", "SuperSafari"])
        let (_, searchService) = makePipeline()

        let results = searchService.search("Safari")

        XCTAssertFalse(results.isEmpty)
        XCTAssertEqual(results.first?.application.name, "Safari", "Exact match should be first")
    }

    func testSearchRankingPrefixMatchBeforeSubstring() {
        // "Terminal" starts with "Term", while "FasterMinal" contains "term" only as an inner substring.
        setMainApplications(["Terminal", "FasterMinal"])
        let (_, searchService) = makePipeline()

        let results = searchService.search("Term")

        XCTAssertFalse(results.isEmpty)
        XCTAssertEqual(results.first?.application.name, "Terminal", "Prefix match should rank higher than substring")
    }

    func testSearchRankingHigherScoreFirst() {
        setMainApplications(["Mail", "Gmail", "Airmail"])
        let (_, searchService) = makePipeline()

        let results = searchService.search("mail")

        for i in 0 ..< (results.count - 1) {
            XCTAssertGreaterThanOrEqual(
                results[i].score,
                results[i + 1].score,
                "Results should be sorted by score in descending order"
            )
        }
        XCTAssertEqual(results.first?.application.name, "Mail", "Mail should rank highest with start-of-string prefix")
    }

    func testSearchRankingAlphabeticalTiebreaker() {
        setMainApplications(["Notes", "News"])
        let (_, searchService) = makePipeline()

        let results = searchService.search("N")

        XCTAssertEqual(results.count, 2, "Should find both apps starting with N")
        if results.count == 2, results[0].score == results[1].score {
            XCTAssertLessThan(
                results[0].application.name,
                results[1].application.name,
                "Same-score results should be alphabetically sorted"
            )
        }
    }

    // MARK: - Rescan Updates Search Results

    func testRescanUpdatesSearchResults() {
        setMainApplications(["Safari", "Mail"])
        let (indexer, searchService) = makePipeline()

        XCTAssertTrue(searchService.search("Music").isEmpty, "Music should not exist initially")

        AppDirectoryFixture.populateDirectory(at: AppDirectoryFixture.applicationsURL, withApps: ["Safari", "Mail", "Music"], in: mockFileSystem)
        indexer.scanForApplications()

        let updatedResults = searchService.search("Music")
        XCTAssertFalse(updatedResults.isEmpty, "Music should be found after rescan")
        XCTAssertEqual(updatedResults.first?.application.name, "Music")
    }

    func testRescanRemovesDeletedApplications() {
        setMainApplications(["Safari", "Mail", "Music"])
        let (indexer, searchService) = makePipeline()

        XCTAssertFalse(searchService.search("Music").isEmpty, "Music should exist initially")

        AppDirectoryFixture.populateDirectory(at: AppDirectoryFixture.applicationsURL, withApps: ["Safari", "Mail"], in: mockFileSystem)
        let musicPath = AppDirectoryFixture.applicationsURL.appendingPathComponent("Music.app").path
        mockFileSystem.existingFiles[musicPath] = false
        mockFileSystem.directoryFlags[musicPath] = false

        indexer.scanForApplications()

        XCTAssertTrue(searchService.search("Music").isEmpty, "Music should not be found after deletion and rescan")
    }

    func testRescanReflectsChangesAcrossAllDirectories() {
        let userApps = AppDirectoryFixture.userApplicationsURL(in: mockFileSystem)
        AppDirectoryFixture.populateDirectory(at: AppDirectoryFixture.systemApplicationsURL, withApps: ["Calculator"], in: mockFileSystem)
        AppDirectoryFixture.populateDirectory(at: AppDirectoryFixture.applicationsURL, withApps: ["Safari"], in: mockFileSystem)
        AppDirectoryFixture.disableOtherRoots(
            keeping: [AppDirectoryFixture.Path.systemApplications, AppDirectoryFixture.Path.applications],
            in: mockFileSystem
        )

        let (indexer, searchService) = makePipeline()
        XCTAssertEqual(indexer.allApplications.count, 2, "Should have 2 apps initially")

        AppDirectoryFixture.populateDirectory(at: AppDirectoryFixture.systemApplicationsURL, withApps: ["Calculator", "Notes"], in: mockFileSystem)
        AppDirectoryFixture.populateDirectory(at: AppDirectoryFixture.applicationsURL, withApps: ["Safari", "Xcode"], in: mockFileSystem)
        AppDirectoryFixture.populateDirectory(at: userApps, withApps: ["CustomApp"], in: mockFileSystem)

        indexer.scanForApplications()

        XCTAssertEqual(indexer.allApplications.count, 5, "Should have 5 apps after rescan")
        XCTAssertFalse(searchService.search("Notes").isEmpty, "Notes should be found after rescan")
        XCTAssertFalse(searchService.search("Xcode").isEmpty, "Xcode should be found after rescan")
        XCTAssertFalse(searchService.search("Custom").isEmpty, "CustomApp should be found after rescan")
    }

    func testRescanClearsOldApplicationsBeforeScanning() {
        setMainApplications(["OldApp1", "OldApp2", "OldApp3"])
        let (indexer, _) = makePipeline()

        XCTAssertEqual(indexer.allApplications.count, 3, "Should have 3 apps initially")

        AppDirectoryFixture.populateDirectory(at: AppDirectoryFixture.applicationsURL, withApps: ["NewApp"], in: mockFileSystem)
        for oldApp in ["OldApp1", "OldApp2", "OldApp3"] {
            let path = AppDirectoryFixture.applicationsURL.appendingPathComponent("\(oldApp).app").path
            mockFileSystem.existingFiles[path] = false
            mockFileSystem.directoryFlags[path] = false
        }

        indexer.scanForApplications()

        XCTAssertEqual(indexer.allApplications.count, 1, "Should have only 1 app after rescan")
        XCTAssertEqual(indexer.allApplications.first?.name, "NewApp")
    }

    // MARK: - Integration with Complex Scenarios

    func testSearchFlowWithSpecialCharactersInAppName() {
        setMainApplications(["Photo-Editor", "Video_Studio", "Music Player Plus"])
        let (_, searchService) = makePipeline()

        XCTAssertFalse(searchService.search("PE").isEmpty, "Should find Photo-Editor with PE query")
        XCTAssertFalse(searchService.search("VS").isEmpty, "Should find Video_Studio with VS query")
    }

    func testSearchFlowWithManyApplications() {
        var appNames = (1 ... 100).map { "TestApp\($0)" }
        appNames.append(contentsOf: ["Safari", "Xcode"])
        setMainApplications(appNames)

        let (indexer, searchService) = makePipeline()

        XCTAssertEqual(indexer.allApplications.count, 102, "Should have all 102 apps indexed")
        let safariResults = searchService.search("Safari")
        XCTAssertFalse(safariResults.isEmpty)
        XCTAssertEqual(safariResults.first?.application.name, "Safari")
        XCTAssertEqual(searchService.search("Test").count, 100, "Should find all 100 TestApp applications")
    }
}
