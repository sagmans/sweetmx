// Shared `MockFileSystem` builders for macOS application scan roots.

import Foundation
@testable import SweetMX

/// Shared helpers for scripting macOS application scan roots on `MockFileSystem` so indexer,
/// search-flow, and launcher suites avoid duplicating root and bundle setup boilerplate.
enum AppDirectoryFixture {
    enum Path {
        static let applications = "/Applications"
        static let systemApplications = "/System/Applications"
        static let userApplicationsFolder = "Applications"
        static let appExtension = ".app"
        static let appSupport = "/Users/testuser/Library/Application Support"
    }

    private enum StandardApps {
        static let system = ["Safari", "Mail"]
        static let main = ["Google Chrome", "Slack"]
    }

    /// URLs match `ApplicationScanRoots.defaultURLs(homeDirectory:)` directory-flag conventions so
    /// `MockFileSystem.directoryContents` dictionary lookups match the production scan roots.
    static let applicationsURL = URL(fileURLWithPath: Path.applications)
    static let systemApplicationsURL = URL(fileURLWithPath: Path.systemApplications)

    static func userApplicationsURL(in fileSystem: MockFileSystem) -> URL {
        fileSystem.mockHomeDirectory.appendingPathComponent(Path.userApplicationsFolder, isDirectory: true)
    }

    /// Populates `url` with `.app` bundle directories for every name in `appNames`.
    static func populateDirectory(at url: URL, withApps appNames: [String], in fileSystem: MockFileSystem) {
        let appURLs = appNames.map { url.appendingPathComponent("\($0)\(Path.appExtension)") }
        fileSystem.addDirectory(at: url, contents: appURLs)
        for appURL in appURLs {
            fileSystem.addFile(at: appURL.path, isDirectory: true)
        }
    }

    /// Marks every standard scan root outside `activePaths` as missing so single-root tests stay isolated.
    static func disableOtherRoots(keeping activePaths: Set<String>, in fileSystem: MockFileSystem) {
        let standardRoots = [
            Path.applications,
            Path.systemApplications,
            userApplicationsURL(in: fileSystem).path,
        ]
        for path in standardRoots where !activePaths.contains(path) {
            fileSystem.existingFiles[path] = false
        }
    }

    /// Populates one scan root with `appNames` and disables the remaining standard scan roots.
    static func setOnlyApplications(at url: URL = applicationsURL, apps appNames: [String], in fileSystem: MockFileSystem) {
        populateDirectory(at: url, withApps: appNames, in: fileSystem)
        disableOtherRoots(keeping: [url.path], in: fileSystem)
    }

    /// Marks all three standard application scan roots as missing.
    static func disableAllRoots(in fileSystem: MockFileSystem) {
        disableOtherRoots(keeping: [], in: fileSystem)
    }

    /// Populates the 4-app launcher fixture (`Safari`, `Mail`, `Google Chrome`, `Slack`) plus an
    /// empty user Applications root shared by launcher model and key-routing suites.
    static func populateStandardLauncherApps(in fileSystem: MockFileSystem) {
        populateDirectory(at: systemApplicationsURL, withApps: StandardApps.system, in: fileSystem)
        populateDirectory(at: applicationsURL, withApps: StandardApps.main, in: fileSystem)
        fileSystem.addDirectory(at: userApplicationsURL(in: fileSystem), contents: [])
    }
}
