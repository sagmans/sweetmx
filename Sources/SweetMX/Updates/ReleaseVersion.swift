// Strict semantic version parsing and fixed GitHub release endpoints for update checks.
//
// Rejects any version text outside `major.minor.patch` and derives browser URLs strictly from the
// constant repository prefix so untrusted response payloads can never redirect users elsewhere.

import Foundation

/// Fixed HTTPS endpoints used by SweetMX update checks and release notices.
nonisolated enum ReleaseEndpoint {
    /// Fixed GitHub releases URL returning a `302` redirect to the latest stable release tag.
    static let latestReleaseURL = url("https://github.com/sagmans/sweetmx/releases/latest")
    /// Constant prefix combined with a validated canonical version to open the release page.
    static let releaseTagBaseURLString = "https://github.com/sagmans/sweetmx/releases/tag/v"

    /// Builds compile-time constant URLs without force unwrapping so typos fail immediately.
    static func url(_ text: String) -> URL {
        guard let parsed = URL(string: text) else {
            preconditionFailure("Invalid release endpoint URL: \(text)")
        }
        return parsed
    }
}

/// Strictly parsed `major.minor.patch` version used for local comparison and display.
///
/// Only non-negative three-part decimal versions without whitespace, leading zeros, prerelease
/// tags, or build metadata are accepted so hostile or unexpected server responses fail closed.
nonisolated struct ReleaseVersion: Equatable, Hashable, Comparable, Sendable {
    private enum Limits {
        /// Bounds parsing work on untrusted redirect headers before splitting components.
        static let maxInputUTF8Bytes = 32
        /// Caps each segment well below `Int.max / 10` so decimal accumulation cannot overflow.
        static let maxComponentValue = 999_999
        static let expectedComponentCount = 3
        static let decimalRadix = 10
        static let dotSeparator: UInt8 = 0x2E
        static let asciiZero: UInt8 = 0x30
        static let asciiNine: UInt8 = 0x39
    }

    private enum BundleKey {
        static let shortVersion = "CFBundleShortVersionString"
    }

    let major: Int
    let minor: Int
    let patch: Int

    /// Canonical `major.minor.patch` form used in menus, dialogs, and URL construction.
    var canonical: String {
        "\(major).\(minor).\(patch)"
    }

    /// Web URL for this release tag built strictly from the fixed GitHub prefix and canonical version.
    var releasePageURL: URL {
        ReleaseEndpoint.url(ReleaseEndpoint.releaseTagBaseURLString + canonical)
    }

    /// Parses a bare `major.minor.patch` string with no `v` prefix or extra suffixes.
    init?(parsing raw: String) {
        let utf8View = raw.utf8
        guard !utf8View.isEmpty, utf8View.count <= Limits.maxInputUTF8Bytes else { return nil }
        let utf8 = Array(utf8View)
        let parts = utf8.split(separator: Limits.dotSeparator, omittingEmptySubsequences: false)
        guard parts.count == Limits.expectedComponentCount,
              let major = Self.parseComponent(parts[0]),
              let minor = Self.parseComponent(parts[1]),
              let patch = Self.parseComponent(parts[2])
        else { return nil }
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// Reads and validates the running bundle's `CFBundleShortVersionString`.
    static func current(in bundle: Bundle = .main) -> ReleaseVersion? {
        guard let raw = bundle.object(forInfoDictionaryKey: BundleKey.shortVersion) as? String else {
            return nil
        }
        return ReleaseVersion(parsing: raw)
    }

    /// Numeric tuple comparison avoids lexical string ordering bugs such as `"1.10.0" < "1.2.0"`.
    static func < (lhs: ReleaseVersion, rhs: ReleaseVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    /// Parses one ASCII decimal component without allowing leading zeros or integer overflow.
    private static func parseComponent(_ bytes: ArraySlice<UInt8>) -> Int? {
        guard !bytes.isEmpty else { return nil }
        if bytes.count > 1, bytes.first == Limits.asciiZero {
            return nil
        }
        var value = 0
        for byte in bytes {
            guard byte >= Limits.asciiZero, byte <= Limits.asciiNine else { return nil }
            let digit = Int(byte - Limits.asciiZero)
            value = value * Limits.decimalRadix + digit
            guard value <= Limits.maxComponentValue else { return nil }
        }
        return value
    }
}
