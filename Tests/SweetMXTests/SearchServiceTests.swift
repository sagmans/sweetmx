// Unit tests for `SearchService` fuzzy ranking, tie-breaking, edge cases, and latency smoke bounds.

@testable import SweetMX
import XCTest

/// Unit tests guarding `SearchService` ranking weights, case folding, tie-breaking, and
/// sub-frame latency bounds against a scripted 10-app catalog (and 500-app smoke catalog).
///
/// `@MainActor` is explicit because `SweetMXTests` disables default main-actor isolation.
@MainActor
final class SearchServiceTests: XCTestCase {
    private var mockFileSystem: MockFileSystem!
    private var indexer: ApplicationIndexer!
    private var searchService: SearchService!

    override func setUp() async throws {
        try await super.setUp()
        mockFileSystem = MockFileSystem()
        setupMockApplications()
        indexer = ApplicationIndexer(fileSystem: mockFileSystem)
        searchService = SearchService(indexer: indexer)
    }

    override func tearDown() async throws {
        mockFileSystem = nil
        indexer = nil
        searchService = nil
        try await super.tearDown()
    }

    /// Scripts `/Applications` with names exercising exact match, prefix, substring, and word-boundary scoring.
    private func setupMockApplications() {
        let appsDir = URL(fileURLWithPath: "/Applications")

        let safari = appsDir.appendingPathComponent("Safari.app")
        let safariTechnology = appsDir.appendingPathComponent("Safari Technology Preview.app")
        let mail = appsDir.appendingPathComponent("Mail.app")
        let music = appsDir.appendingPathComponent("Music.app")
        // Multi-word name used to verify space-delimited word-boundary bonuses.
        let photoShop = appsDir.appendingPathComponent("Photo Shop.app")
        let xcode = appsDir.appendingPathComponent("Xcode.app")
        let finder = appsDir.appendingPathComponent("Finder.app")
        let terminal = appsDir.appendingPathComponent("Terminal.app")
        let textEdit = appsDir.appendingPathComponent("TextEdit.app")
        let appStore = appsDir.appendingPathComponent("App Store.app")

        let allApps = [safari, safariTechnology, mail, music, photoShop, xcode, finder, terminal, textEdit, appStore]

        mockFileSystem.addDirectory(at: appsDir, contents: allApps)
        mockFileSystem.existingFiles["/System/Applications"] = false
        let userApps = mockFileSystem.mockHomeDirectory.appendingPathComponent("Applications")
        mockFileSystem.existingFiles[userApps.path] = false

        for app in allApps {
            mockFileSystem.existingFiles[app.path] = true
            mockFileSystem.directoryFlags[app.path] = true
        }
    }

    // MARK: - Test Exact Match Scores Highest

    func testExactMatchScoresHighest() {
        let results = searchService.search("Safari")

        XCTAssertFalse(results.isEmpty, "Should find results for 'Safari'")
        XCTAssertEqual(results.first?.application.name, "Safari", "Exact match should be first")

        // Both names share the same "Safari" prefix score, so alphabetical order must break the tie.
        if results.count >= 2 {
            let safariResult = results.first { $0.application.name == "Safari" }
            let safariTechResult = results.first { $0.application.name == "Safari Technology Preview" }

            if let safari = safariResult, let safariTech = safariTechResult {
                XCTAssertGreaterThanOrEqual(safari.score, safariTech.score,
                                            "Exact match 'Safari' should score >= 'Safari Technology Preview'")
            }
        }

        let firstResult = results.first
        XCTAssertEqual(firstResult?.application.name, "Safari",
                       "Safari should appear before Safari Technology Preview")
    }

    // MARK: - Test Prefix Match Scores Higher Than Substring

    func testPrefixMatchScoresHigherThanSubstring() {
        let results = searchService.search("Saf")

        XCTAssertFalse(results.isEmpty, "Should find results for 'Saf'")
        XCTAssertEqual(results.first?.application.name, "Safari",
                       "Prefix match should prioritize Safari")
    }

    // MARK: - Test Consecutive Character Bonus

    func testConsecutiveCharacterBonus() {
        let safResults = searchService.search("saf")
        let sResults = searchService.search("s")

        let safariFromSaf = safResults.first { $0.application.name == "Safari" }
        let safariFromS = sResults.first { $0.application.name == "Safari" }

        XCTAssertNotNil(safariFromSaf, "'saf' should match Safari")
        XCTAssertNotNil(safariFromS, "'s' should match Safari")

        // Both match as substrings at index 0 (same base and start bonuses); `saf` adds character and consecutive bonuses.
        if let saf = safariFromSaf, let s = safariFromS {
            XCTAssertGreaterThan(saf.score, s.score,
                                 "Consecutive 'saf' should score higher than single 's'")
        }
    }

    func testConsecutiveMatchesBeatNonConsecutive() {
        // Same-length queries isolate consecutive runs ('mai') from a gapped subsequence ('mil').
        let consecutiveResults = searchService.search("mai")
        let nonConsecutiveResults = searchService.search("mil")

        let mailFromMai = consecutiveResults.first { $0.application.name == "Mail" }
        let mailFromMil = nonConsecutiveResults.first { $0.application.name == "Mail" }

        XCTAssertNotNil(mailFromMai, "'mai' should match Mail")
        XCTAssertNotNil(mailFromMil, "'mil' should match Mail")

        if let mai = mailFromMai, let mil = mailFromMil {
            XCTAssertGreaterThan(mai.score, mil.score,
                                 "Consecutive 'mai' should score higher than non-consecutive 'mil'")
        }
    }

    // MARK: - Test Word Boundary Bonus

    func testWordBoundaryBonus() {
        let results = searchService.search("PS")

        let photoShop = results.first { $0.application.name == "Photo Shop" }
        XCTAssertNotNil(photoShop, "'PS' should match 'Photo Shop' via word boundaries")

        if let ps = photoShop {
            XCTAssertGreaterThan(ps.score, 0, "'PS' matching 'Photo Shop' should have positive score")
        }
    }

    // MARK: - Test Case Insensitivity

    func testCaseInsensitivity() {
        let uppercaseResults = searchService.search("SAFARI")
        let lowercaseResults = searchService.search("safari")
        let mixedCaseResults = searchService.search("SaFaRi")

        XCTAssertFalse(uppercaseResults.isEmpty, "Uppercase 'SAFARI' should find results")
        XCTAssertFalse(lowercaseResults.isEmpty, "Lowercase 'safari' should find results")
        XCTAssertFalse(mixedCaseResults.isEmpty, "Mixed case 'SaFaRi' should find results")

        XCTAssertEqual(uppercaseResults.first?.application.name, "Safari")
        XCTAssertEqual(lowercaseResults.first?.application.name, "Safari")
        XCTAssertEqual(mixedCaseResults.first?.application.name, "Safari")

        XCTAssertEqual(uppercaseResults.first?.score, lowercaseResults.first?.score,
                       "Case should not affect score")
        XCTAssertEqual(lowercaseResults.first?.score, mixedCaseResults.first?.score,
                       "Case should not affect score")
    }

    // MARK: - Test No Match Returns Empty Results

    func testNoMatchReturnsEmptyResults() {
        let results = searchService.search("xyz")

        XCTAssertTrue(results.isEmpty, "Query 'xyz' should return no results")
    }

    func testNoMatchWithLongQuery() {
        let results = searchService.search("nonexistentapplication")

        XCTAssertTrue(results.isEmpty, "Query 'nonexistentapplication' should return no results")
    }

    // MARK: - Test Empty Query Returns Empty Results

    func testEmptyQueryReturnsEmptyResults() {
        let results = searchService.search("")

        XCTAssertTrue(results.isEmpty, "Empty query should return empty results")
    }

    // MARK: - Test Result Ordering

    func testResultOrderingByScore() {
        let results = searchService.search("a")

        for i in 0 ..< (results.count - 1) {
            XCTAssertGreaterThanOrEqual(results[i].score, results[i + 1].score,
                                        "Results should be sorted by score in descending order")
        }
    }

    func testResultOrderingAlphabeticalTiebreaker() {
        let results = searchService.search("x")

        XCTAssertFalse(results.isEmpty, "Should find Xcode")
        XCTAssertEqual(results.first?.application.name, "Xcode")
    }

    func testAlphabeticalTiebreakerForSameScore() {
        let results = searchService.search("e")

        var previousScore: Int?
        var previousName: String?

        for result in results {
            if let prevScore = previousScore, let prevName = previousName, result.score == prevScore {
                XCTAssertGreaterThanOrEqual(result.application.name, prevName,
                                            "Same-score results should be alphabetically sorted")
            }
            previousScore = result.score
            previousName = result.application.name
        }
    }

    // MARK: - Additional Edge Cases

    func testSingleCharacterQuery() {
        let results = searchService.search("s")

        XCTAssertFalse(results.isEmpty, "Single character 's' should find results")
        let safariFound = results.contains { $0.application.name == "Safari" }
        XCTAssertTrue(safariFound, "Should find Safari with single character 's'")
    }

    func testWhitespaceInQuery() {
        let results = searchService.search("App Store")

        let appStoreFound = results.contains { $0.application.name == "App Store" }
        XCTAssertTrue(appStoreFound, "Should find 'App Store' with space in query")
    }

    func testPartialMatchAcrossWords() {
        let results = searchService.search("te")

        XCTAssertFalse(results.isEmpty, "'te' should find results")

        let terminalFound = results.contains { $0.application.name == "Terminal" }
        let textEditFound = results.contains { $0.application.name == "TextEdit" }

        XCTAssertTrue(terminalFound, "'te' should match Terminal")
        XCTAssertTrue(textEditFound, "'te' should match TextEdit")
    }

    func testScoreOnlyPositiveMatches() {
        let results = searchService.search("m")

        for result in results {
            XCTAssertGreaterThan(result.score, 0,
                                 "All returned results should have positive scores")
        }
    }

    // MARK: - Performance Tests

    func testFuzzyMatcherPerformanceWithManyApplications() {
        let largeMockFS = MockFileSystem()
        let appsDir = URL(fileURLWithPath: "/Applications")

        var appURLs: [URL] = []
        for i in 0 ..< 500 {
            let appURL = appsDir.appendingPathComponent("Application\(i).app")
            appURLs.append(appURL)
            largeMockFS.existingFiles[appURL.path] = true
            largeMockFS.directoryFlags[appURL.path] = true
        }

        largeMockFS.addDirectory(at: appsDir, contents: appURLs)
        largeMockFS.existingFiles["/System/Applications"] = false
        let userApps = largeMockFS.mockHomeDirectory.appendingPathComponent("Applications")
        largeMockFS.existingFiles[userApps.path] = false

        let largeIndexer = ApplicationIndexer(fileSystem: largeMockFS)
        let largeSearchService = SearchService(indexer: largeIndexer)

        XCTAssertEqual(largeIndexer.allApplications.count, 500, "Should have 500 apps")

        // 10 ms ceiling guards keystroke-latency regressions even in unoptimized test builds.
        let start = CFAbsoluteTimeGetCurrent()
        let results = largeSearchService.search("app")
        let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000

        XCTAssertFalse(results.isEmpty, "Should find results")
        XCTAssertLessThan(elapsed, 10.0, "Search should complete in under 10ms for 500 apps, took \(elapsed)ms")
    }

    func testFuzzyMatcherPerformanceSingleMatch() {
        let query = ContiguousArray("safari".utf8)
        let candidate = ContiguousArray("safari technology preview".utf8)

        let start = CFAbsoluteTimeGetCurrent()
        for _ in 0 ..< 10000 {
            _ = FuzzyMatcher.matchWithIndicesUTF8(queryBytes: query, candidateBytes: candidate)
        }
        let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000
        let perMatch = elapsed / 10000

        XCTAssertLessThan(perMatch, 0.01, "Single match should be under 0.01ms (10μs), was \(perMatch)ms")
    }
}
