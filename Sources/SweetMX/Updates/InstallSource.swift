// Install-path detection for SweetMX release upgrade instructions.
//
// Reuses `HomebrewReceipt.findCaskToken` so an app managed by Homebrew can be distinguished from a
// standalone disk-image or development copy without duplicating Caskroom parsing logic.

import Foundation

/// How the running copy of SweetMX was installed on this Mac, used to tailor upgrade guidance.
nonisolated enum InstallSource: Equatable, Sendable {
    /// Managed by Homebrew; carries a token validated by `HomebrewReceipt.findCaskToken`.
    case homebrew(caskToken: String)
    /// Standalone disk-image install or unbundled development copy updated manually via GitHub Releases.
    case releaseDownload

    private enum Constants {
        /// Skip Caskroom disk inspection for unbundled dev or test binaries.
        static let bundlePathExtension = "app"
        static let homebrewUpgradeCommandPrefix = "brew upgrade --cask "
    }

    /// Validated `brew upgrade --cask <token>` command when managed by Homebrew, else `nil`.
    var upgradeCommand: String? {
        switch self {
        case let .homebrew(token):
            // `token` passed `HomebrewReceipt.isValid(token:)` before entering `.homebrew`.
            "\(Constants.homebrewUpgradeCommandPrefix)\(token)"
        case .releaseDownload:
            nil
        }
    }

    /// Inspects Caskroom receipts for a symlink pointing to `bundleURL`, falling back to
    /// `.releaseDownload` for unbundled dev binaries or standalone copies.
    static func detect(
        bundleURL: URL = Bundle.main.bundleURL,
        caskroomRoots: [String] = HomebrewReceipt.caskroomRoots,
        fileSystem: FileSystemProtocol = SystemFileManager()
    ) -> InstallSource {
        guard bundleURL.isFileURL,
              bundleURL.pathExtension.lowercased() == Constants.bundlePathExtension
        else {
            return .releaseDownload
        }
        let token = HomebrewReceipt.findCaskToken(
            forBundleURL: bundleURL,
            caskroomRoots: caskroomRoots,
            fileSystem: fileSystem
        )
        return token.map(InstallSource.homebrew(caskToken:)) ?? .releaseDownload
    }
}
