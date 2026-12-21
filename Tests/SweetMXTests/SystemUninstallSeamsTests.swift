// Real-filesystem and mapping tests for uninstall `System*` seams without calling Finder Trash.

@testable import SweetMX
import XCTest

/// Runs the uninstall seams against a real temporary folder, because the mocks cannot show how the
/// system treats links, permissions, sizes and signatures. It never calls the real Trash move.
@MainActor
final class SystemUninstallSeamsTests: XCTestCase {
    private enum Names {
        static let rootPrefix = "sweetmx-seams-"
        static let directory = "dir"
        static let missing = "missing"
        static let target = "target"
        static let link = "link"
        static let file = "file"
        static let fileContents = "contents"
        static let tree = "tree"
        static let leaf = "leaf"
        static let bundle = "Throwaway.app"
        static let contentsFolder = "Contents"
        static let macOSFolder = "MacOS"
        static let infoPlist = "Info.plist"
    }

    private enum Fixture {
        static let readOnlyMode: Int16 = 0o555
        static let writableMode: Int16 = 0o755
        static let leafCount = 5
        static let leafBytes = 8192
        /// Far above the allocation of any link, so a followed link would show.
        static let largeFileBytes = 1_048_576
        static let underLimit = 100
        static let belowEntryCount = 3
        static let unmappedCode = -42
        static let invalidURLCode = -50
        static let eventFailedCode = -10000
        static let minTimeoutSeconds: TimeInterval = 1
        static let defaultFinderTimeoutSeconds: TimeInterval = 120
        static let maxTimeoutSeconds: TimeInterval = 3600
        static let shortProbeTimeout: Duration = .seconds(5)
        static let sealedVarPath = "/var"
        static let belowSealedVarDepth = 3
    }

    private var root: URL!
    private let fileSystem = SystemFileManager()

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("\(Names.rootPrefix)\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        // A read-only folder from a test cannot be removed until it is writable again.
        try? FileManager.default.setAttributes([.posixPermissions: Fixture.writableMode], ofItemAtPath: root.appendingPathComponent(Names.target).path)
        try FileManager.default.removeItem(at: root)
        root = nil
        try await super.tearDown()
    }

    private func makeDirectory(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeTree(leaves: Int) throws -> URL {
        let tree = try makeDirectory(Names.tree)
        for index in 0 ..< leaves {
            try Data(count: Fixture.leafBytes).write(to: tree.appendingPathComponent("\(Names.leaf)\(index)"))
        }
        return tree
    }

    func testIsSymbolicLinkTrueOnlyForTheLink() throws {
        let target = try makeDirectory(Names.target)
        let link = root.appendingPathComponent(Names.link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        XCTAssertTrue(fileSystem.isSymbolicLink(at: link))
        XCTAssertTrue(fileSystem.isSymbolicLink(at: URL(fileURLWithPath: link.path + "/")))
        XCTAssertFalse(fileSystem.isSymbolicLink(at: target))

        // Swapping a directory for a link must still be detected when checked with the same URL value.
        let swapped = try makeDirectory(Names.tree)
        XCTAssertFalse(fileSystem.isSymbolicLink(at: swapped))
        try FileManager.default.removeItem(at: swapped)
        try FileManager.default.createSymbolicLink(at: swapped, withDestinationURL: target)
        XCTAssertTrue(fileSystem.isSymbolicLink(at: swapped))

        // Non-file URLs must never be reinterpreted against the local filesystem (e.g. `/var`).
        let remoteURL = try XCTUnwrap(URL(string: "https://example.com/var"))
        XCTAssertFalse(fileSystem.isSymbolicLink(at: remoteURL))
    }

    func testResolvingSymlinksFollowsTheLink() throws {
        let target = try makeDirectory(Names.target)
        let link = root.appendingPathComponent(Names.link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        XCTAssertEqual(fileSystem.resolvingSymlinks(link).path, fileSystem.resolvingSymlinks(target).path)
    }

    func testIsWritableDirectoryDistinguishesWritableReadOnlyAndFile() throws {
        let writable = try makeDirectory(Names.tree)
        let readOnly = try makeDirectory(Names.target)
        try FileManager.default.setAttributes([.posixPermissions: Fixture.readOnlyMode], ofItemAtPath: readOnly.path)
        let file = root.appendingPathComponent(Names.file)
        try Data().write(to: file)

        XCTAssertTrue(fileSystem.isWritableDirectory(at: writable))
        XCTAssertFalse(fileSystem.isWritableDirectory(at: readOnly))
        XCTAssertFalse(fileSystem.isWritableDirectory(at: file))
    }

    func testReadDataHonorsBoundLinksAndMissingFiles() throws {
        let folder = try makeDirectory(Names.tree)
        let file = folder.appendingPathComponent(Names.file)
        try Data(count: Fixture.leafCount).write(to: file)
        let link = folder.appendingPathComponent(Names.link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)

        XCTAssertEqual(fileSystem.readData(at: file, maxBytes: Fixture.leafCount)?.count, Fixture.leafCount)
        XCTAssertNil(fileSystem.readData(at: file, maxBytes: Fixture.leafCount - 1))
        XCTAssertNil(fileSystem.readData(at: link, maxBytes: Fixture.underLimit))
        XCTAssertNil(fileSystem.readData(at: folder, maxBytes: Fixture.underLimit))
        XCTAssertNil(fileSystem.readData(at: folder.appendingPathComponent(Names.leaf), maxBytes: Fixture.underLimit))
    }

    func testAllocatedSizeCountsEntriesUnderTheLimit() throws {
        let tree = try makeTree(leaves: Fixture.leafCount)

        let size = try XCTUnwrap(fileSystem.allocatedSize(at: tree, limit: Fixture.underLimit))

        XCTAssertGreaterThanOrEqual(size, Int64(Fixture.leafCount * Fixture.leafBytes))
    }

    func testAllocatedSizeIsNilOverTheLimit() throws {
        let tree = try makeTree(leaves: Fixture.leafCount)

        XCTAssertNil(fileSystem.allocatedSize(at: tree, limit: Fixture.belowEntryCount))
    }

    func testAllocatedSizeAtExactlyTheLimitIsCounted() throws {
        let tree = try makeTree(leaves: Fixture.leafCount)

        XCTAssertNotNil(fileSystem.allocatedSize(at: tree, limit: Fixture.leafCount))
        XCTAssertNil(fileSystem.allocatedSize(at: tree, limit: Fixture.leafCount - 1))
    }

    func testAllocatedSizeDoesNotFollowASymlinkInsideTheTree() throws {
        let tree = try makeTree(leaves: 1)
        let outside = try makeDirectory(Names.target)
        for index in 0 ..< Fixture.leafCount {
            try Data(count: Fixture.leafBytes).write(to: outside.appendingPathComponent("\(Names.leaf)\(index)"))
        }
        try FileManager.default.createSymbolicLink(at: tree.appendingPathComponent(Names.link), withDestinationURL: outside)

        // One leaf plus the link itself: the five files behind the link are not visited.
        XCTAssertNotNil(fileSystem.allocatedSize(at: tree, limit: 2))
    }

    func testFinderOutcomeMapping() {
        XCTAssertEqual(SystemFinderTrash.outcome(forCode: 0), .moved)
        XCTAssertEqual(SystemFinderTrash.outcome(forCode: -1743), .consentRefused)
        XCTAssertEqual(SystemFinderTrash.outcome(forCode: -128), .cancelled)
        XCTAssertEqual(SystemFinderTrash.outcome(forCode: -1712), .timedOut)
        XCTAssertEqual(SystemFinderTrash.outcome(forCode: Fixture.unmappedCode), .failed(code: Fixture.unmappedCode))
        XCTAssertEqual(SystemFinderTrash.outcome(forSendErrorCode: 0), .failed(code: Fixture.eventFailedCode))
        XCTAssertEqual(SystemFinderTrash.outcome(forSendErrorCode: -1743), .consentRefused)
    }

    func testFinderTimeoutClamping() {
        XCTAssertEqual(SystemFinderTrash.boundedTimeoutSeconds(for: .seconds(0)), Fixture.minTimeoutSeconds)
        XCTAssertEqual(SystemFinderTrash.boundedTimeoutSeconds(for: .seconds(-5)), Fixture.minTimeoutSeconds)
        XCTAssertEqual(
            SystemFinderTrash.boundedTimeoutSeconds(for: .seconds(Int(Fixture.defaultFinderTimeoutSeconds))),
            Fixture.defaultFinderTimeoutSeconds
        )
        XCTAssertEqual(SystemFinderTrash.boundedTimeoutSeconds(for: .seconds(100_000)), Fixture.maxTimeoutSeconds)
    }

    func testFinderRejectsInvalidURLs() async throws {
        let invalidURLs = try [
            XCTUnwrap(URL(string: "https://example.com/Sample.app")),
            XCTUnwrap(URL(string: "file://remote-host/Applications/Sample.app")),
            XCTUnwrap(URL(string: "file:///")),
            XCTUnwrap(URL(string: "file:///Applications/../etc/passwd")),
            XCTUnwrap(URL(string: "file:///Applications/Sample.app?query=1")),
            XCTUnwrap(URL(string: "file:///Applications/Sample.app#frag")),
        ]
        let finder = SystemFinderTrash()
        for url in invalidURLs {
            let outcome = await finder.moveToTrash(url, timeout: Fixture.shortProbeTimeout)
            XCTAssertEqual(outcome, .failed(code: Fixture.invalidURLCode), url.absoluteString)
        }
    }

    func testPathSafetyHelpersRejectNonLocalAndUnstandardizedURLs() throws {
        let remoteHTTPS = try XCTUnwrap(URL(string: "https://example.com/var/Sample.app"))
        let remoteFile = try XCTUnwrap(URL(string: "file://remote-host/var/Sample.app"))
        let relativeFile = try XCTUnwrap(URL(string: "file:var/Sample.app"))
        let unstandardized = try XCTUnwrap(URL(string: "file:///Applications/../Applications/Sample.app"))

        for url in [remoteHTTPS, remoteFile, relativeFile] {
            XCTAssertFalse(fileSystem.hasSymbolicLinkComponent(at: url), url.absoluteString)
            XCTAssertFalse(fileSystem.resolvesInPlace(url), url.absoluteString)
        }
        XCTAssertFalse(fileSystem.resolvesInPlace(unstandardized))
        // A path shallower than `startingAtComponentCount` does not probe above the floor.
        XCTAssertFalse(
            fileSystem.hasSymbolicLinkComponent(
                at: URL(fileURLWithPath: Fixture.sealedVarPath),
                startingAtComponentCount: Fixture.belowSealedVarDepth
            )
        )
    }

    func testAllocatedSizeOfARegularFileIsItsOwnSize() throws {
        let file = root.appendingPathComponent(Names.file)
        try Data(count: Fixture.leafBytes).write(to: file)

        let size = try XCTUnwrap(fileSystem.allocatedSize(at: file, limit: Fixture.underLimit))

        XCTAssertGreaterThanOrEqual(size, Int64(Fixture.leafBytes))
    }

    func testAllocatedSizeOfAFolderCountsItsContents() throws {
        let tree = try makeTree(leaves: Fixture.leafCount)

        let size = try XCTUnwrap(fileSystem.allocatedSize(at: tree, limit: Fixture.underLimit))

        XCTAssertGreaterThanOrEqual(size, Int64(Fixture.leafCount * Fixture.leafBytes))
    }

    func testAllocatedSizeOfALinkIsNotTheSizeOfItsTarget() throws {
        let target = root.appendingPathComponent(Names.target)
        try Data(count: Fixture.largeFileBytes).write(to: target)
        let link = root.appendingPathComponent(Names.link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let targetSize = try XCTUnwrap(fileSystem.allocatedSize(at: target, limit: Fixture.underLimit))
        let linkSize = try XCTUnwrap(fileSystem.allocatedSize(at: link, limit: Fixture.underLimit))

        XCTAssertLessThan(linkSize, targetSize, "The link must count as itself; the file behind it is not followed")
    }

    func testAllocatedSizeIsNilWhenMissing() {
        XCTAssertNil(fileSystem.allocatedSize(at: root.appendingPathComponent(Names.file), limit: Fixture.underLimit))
    }

    func testCodeIdentityIsNilForUnsignedBundle() throws {
        let bundle = try makeDirectory(Names.bundle)
        let contents = bundle.appendingPathComponent(Names.contentsFolder, isDirectory: true)
        try FileManager.default.createDirectory(at: contents.appendingPathComponent(Names.macOSFolder), withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: contents.appendingPathComponent(Names.infoPlist))

        XCTAssertNil(SystemCodeIdentity().signedIdentifier(at: bundle))
    }

    func testItemKindDirectory() throws {
        XCTAssertEqual(try fileSystem.itemKind(at: makeDirectory(Names.directory)), .directory)
    }

    func testItemKindSymlinkToDirectoryIsSymbolicLink() throws {
        let target = try makeDirectory(Names.target)
        let link = root.appendingPathComponent(Names.link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        XCTAssertEqual(try fileSystem.itemKind(at: link), .symbolicLink)
    }

    func testItemKindMissing() throws {
        XCTAssertEqual(try fileSystem.itemKind(at: root.appendingPathComponent(Names.missing)), .missing)
    }

    func testItemKindRegularFileIsOther() throws {
        let file = root.appendingPathComponent(Names.file)
        try Data(Names.fileContents.utf8).write(to: file)

        XCTAssertEqual(try fileSystem.itemKind(at: file), .other)
    }
}
