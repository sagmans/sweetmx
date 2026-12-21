// Versioned, non-PII snapshot schema and validator for SweetMX app-level feature settings.
//
// Keeps schema rules and bundle-path hashing separate from `AppSettingsStore` and
// `AppSettingsReconciler` so callers like `LoginItemMenu` avoid I/O and observation coupling.

import CryptoKit
import Foundation

/// Shared `UserDefaults` keys for World Clock preferences so `AppSettingsReconciler` and
/// `WorldClock` models never drift on key names.
enum WorldClockDefaultsKey {
    static let cities = "WorldClock.cities"
    static let homeCity = "WorldClock.homeCity"
}

/// Versioned, non-PII representation of SweetMX's app-level feature settings.
struct AppSettingsSnapshot: Codable, Equatable, Sendable {
    static let currentVersion = 1

    /// Bounds and formatting constants enforcing payload caps and locale-free hex validation.
    enum Limit {
        /// Caps JSON reads and writes so corrupt or adversarial files cannot bloat memory at startup.
        static let maxBytes = 64 * 1024
        /// Expected byte length of a lowercase SHA-256 hex digest.
        static let bundleDigestLength = 64
        /// Caps persisted pinned cities to match `WorldClockCatalog.maxSelectedCities`.
        static let maxWorldClockCities = WorldClockCatalog.maxSelectedCities
        static let bundlePathExtension = "app"
        static let hexByteFormat = "%02x"
        /// Explicit ASCII bounds avoid locale-sensitive character classification during digest checks.
        static let asciiZero: UInt8 = 0x30
        static let asciiNine: UInt8 = 0x39
        static let asciiLowerA: UInt8 = 0x61
        static let asciiLowerF: UInt8 = 0x66
    }

    static let empty = AppSettingsSnapshot(
        version: currentVersion,
        applicationShortcut: nil,
        clipboardShortcut: nil,
        scratchpadShortcut: nil,
        worldClockShortcut: nil,
        scratchpadFrame: nil,
        clipboardCapturePaused: nil,
        uninstallEnabled: nil,
        windowManagerTiling: nil,
        gestureGuidanceShown: nil,
        updateCheckEnabled: nil,
        rankingTrackingPaused: nil,
        worldClockCities: nil,
        worldClockHomeCity: nil,
        launchAtLogin: nil,
        launchAtLoginBundleDigest: nil
    )

    let version: Int
    var applicationShortcut: String?
    var clipboardShortcut: String?
    var scratchpadShortcut: String?
    var worldClockShortcut: String?
    var scratchpadFrame: ScratchpadFrame?
    var clipboardCapturePaused: Bool?
    var uninstallEnabled: Bool?
    var windowManagerTiling: Bool?
    var gestureGuidanceShown: Bool?
    var updateCheckEnabled: Bool?
    var rankingTrackingPaused: Bool?
    var worldClockCities: [String]?
    var worldClockHomeCity: String?
    var launchAtLogin: Bool?
    /// Lowercase SHA-256 hex digest of the standardized `.app` bundle path when `launchAtLogin`
    /// was recorded, so bundle relocation replays intent without storing paths or usernames.
    var launchAtLoginBundleDigest: String?

    /// Verifies schema version, pairwise-distinct valid hotkey presets, frame bounds, World Clock
    /// identifiers, and digest hex format.
    var isValid: Bool {
        guard version == Self.currentVersion else { return false }
        let shortcuts = [
            applicationShortcut,
            clipboardShortcut,
            scratchpadShortcut,
            worldClockShortcut,
        ].compactMap(\.self)
        guard shortcuts.allSatisfy({ HotkeyPreset(rawValue: $0) != nil }),
              Set(shortcuts).count == shortcuts.count
        else { return false }
        if let frame = scratchpadFrame, !frame.isValid {
            return false
        }
        if let cities = worldClockCities, !Self.isValidWorldClockCities(cities) {
            return false
        }
        if let homeCity = worldClockHomeCity, !Self.isValidWorldClockCityID(homeCity) {
            return false
        }
        if let digest = launchAtLoginBundleDigest, !Self.isValidDigest(digest) {
            return false
        }
        return true
    }

    /// True when at least one non-nil feature setting is recorded.
    var hasAnySetting: Bool {
        applicationShortcut != nil
            || clipboardShortcut != nil
            || scratchpadShortcut != nil
            || worldClockShortcut != nil
            || scratchpadFrame != nil
            || clipboardCapturePaused != nil
            || uninstallEnabled != nil
            || windowManagerTiling != nil
            || gestureGuidanceShown != nil
            || updateCheckEnabled != nil
            || rankingTrackingPaused != nil
            || worldClockCities != nil
            || worldClockHomeCity != nil
            || launchAtLogin != nil
    }

    /// Validates a bounded, unique list of World Clock city identifiers so snapshot and defaults
    /// reconciliation apply identical fail-closed constraints.
    static func isValidWorldClockCities(_ cities: [String]) -> Bool {
        cities.count <= Limit.maxWorldClockCities
            && Set(cities).count == cities.count
            && cities.allSatisfy(isValidWorldClockCityID)
    }

    /// Validates lowercase ASCII city slug format (`a-z`, `0-9`, `-`, length 1...64, no
    /// leading, trailing, or consecutive `-`) and confirms membership in `WorldClockCatalog`.
    static func isValidWorldClockCityID(_ id: String) -> Bool {
        WorldClockCatalog.isValidSlugFormat(id) && WorldClockCatalog.contains(id: id)
    }

    /// Encodes a validated snapshot with sorted keys within `Limit.maxBytes`.
    func encode() -> Data? {
        guard isValid else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self), data.count <= Limit.maxBytes else { return nil }
        return data
    }

    /// Decodes and validates a bounded JSON settings payload.
    static func decode(from data: Data) -> AppSettingsSnapshot? {
        guard data.count <= Limit.maxBytes,
              let snapshot = try? JSONDecoder().decode(AppSettingsSnapshot.self, from: data),
              snapshot.isValid
        else { return nil }
        return snapshot
    }

    /// Computes a non-PII lowercase SHA-256 digest of a standardized `.app` bundle path.
    static func bundlePathDigest(for bundleURL: URL) -> String? {
        guard bundleURL.isFileURL,
              bundleURL.pathExtension.lowercased() == Limit.bundlePathExtension
        else { return nil }
        let path = bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
        guard !path.isEmpty else { return nil }
        let digest = SHA256.hash(data: Data(path.utf8))
        return digest.map { String(format: Limit.hexByteFormat, $0) }.joined()
    }

    /// Accepts only canonical lowercase SHA-256 hex matching `bundlePathDigest(for:)`.
    private static func isValidDigest(_ value: String) -> Bool {
        value.utf8.count == Limit.bundleDigestLength
            && value.utf8.allSatisfy { byte in
                (byte >= Limit.asciiZero && byte <= Limit.asciiNine)
                    || (byte >= Limit.asciiLowerA && byte <= Limit.asciiLowerF)
            }
    }
}
