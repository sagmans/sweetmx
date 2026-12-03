// Hardened atomic persistence for SweetMX app-level feature settings.
//
// Stores all non-TOML feature configuration (App Search & Clipboard History shortcuts, clipboard
// capture pause, App Uninstall toggle, Window Manager toggle, trackpad gesture guidance state, and
// Launch at Login intent) in `~/Library/Application Support/SweetMX/app-settings.json` (`0700` dir,
// `0600` file via `WMPlatform.PrivateFileStore`). Stays bidirectionally compatible with
// `UserDefaults` (`defaults write`, `defaults delete <key>`, launch arguments, and
// `LegacyDataMigration`) while surviving plist resets, bundle relocations between `~/Applications`
// and `/Applications`, and dev/production channel switches.

import CryptoKit
import Foundation
import OSLog
import WMPlatform

/// Versioned, non-PII representation of SweetMX's app-level feature settings.
struct AppSettingsSnapshot: Codable, Equatable, Sendable {
    static let currentVersion = 1

    enum Limit {
        static let maxBytes = 64 * 1024
        static let bundleDigestLength = 64
        static let tempPrefix = ".app-settings-"
    }

    static let empty = AppSettingsSnapshot(
        version: currentVersion,
        applicationShortcut: nil,
        clipboardShortcut: nil,
        clipboardCapturePaused: nil,
        uninstallEnabled: nil,
        windowManagerTiling: nil,
        gestureGuidanceShown: nil,
        launchAtLogin: nil,
        launchAtLoginBundleDigest: nil
    )

    let version: Int
    var applicationShortcut: String?
    var clipboardShortcut: String?
    var clipboardCapturePaused: Bool?
    var uninstallEnabled: Bool?
    var windowManagerTiling: Bool?
    var gestureGuidanceShown: Bool?
    var launchAtLogin: Bool?
    /// Lowercase SHA-256 hex digest of the standardized `.app` bundle path when `launchAtLogin`
    /// was recorded, so bundle relocation replays intent without storing paths or usernames.
    var launchAtLoginBundleDigest: String?

    var isValid: Bool {
        guard version == Self.currentVersion else { return false }
        if let app = applicationShortcut, HotkeyPreset(rawValue: app) == nil {
            return false
        }
        if let clip = clipboardShortcut, HotkeyPreset(rawValue: clip) == nil {
            return false
        }
        if let app = applicationShortcut, let clip = clipboardShortcut, app == clip {
            return false
        }
        if let digest = launchAtLoginBundleDigest, !Self.isValidDigest(digest) {
            return false
        }
        return true
    }

    var hasAnySetting: Bool {
        applicationShortcut != nil
            || clipboardShortcut != nil
            || clipboardCapturePaused != nil
            || uninstallEnabled != nil
            || windowManagerTiling != nil
            || gestureGuidanceShown != nil
            || launchAtLogin != nil
    }

    func encode() -> Data? {
        guard isValid else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self), data.count <= Limit.maxBytes else { return nil }
        return data
    }

    static func decode(from data: Data) -> AppSettingsSnapshot? {
        guard data.count <= Limit.maxBytes,
              let snapshot = try? JSONDecoder().decode(AppSettingsSnapshot.self, from: data),
              snapshot.isValid
        else { return nil }
        return snapshot
    }

    static func bundlePathDigest(for bundleURL: URL) -> String? {
        guard bundleURL.isFileURL,
              bundleURL.pathExtension.lowercased() == "app"
        else { return nil }
        let path = bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
        guard !path.isEmpty else { return nil }
        let digest = SHA256.hash(data: Data(path.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func isValidDigest(_ value: String) -> Bool {
        value.utf8.count == Limit.bundleDigestLength
            && value.utf8.allSatisfy { byte in
                (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte)
                    || (UInt8(ascii: "a") ... UInt8(ascii: "f")).contains(byte)
            }
    }
}

/// Synchronizes `app-settings.json` with `UserDefaults` and `LoginItemMenu` using `PrivateFileStore`.
final class AppSettingsStore {
    static let fileName = "app-settings.json"
    /// Marker recorded in `UserDefaults` once a domain has been reconciled with `app-settings.json`.
    /// Distinguishes an individual `defaults delete com.sagmans.sweetmx Uninstall.enabled` (marker
    /// stays set, so the deletion is honored) from a full domain reset or fresh Mac (marker is
    /// absent, so every persisted setting replays from `app-settings.json`).
    static let syncedMarkerKey = "AppSettings.synced"

    private enum DefaultsKey {
        static let applicationShortcut = HotkeyManager.preferenceKey(for: .application)
        static let clipboardShortcut = HotkeyManager.preferenceKey(for: .clipboard)
        static let clipboardCapturePaused = ClipboardManager.capturePausedKey
        static let uninstallEnabled = UninstallSettings.preferenceKey
        static let windowManagerTiling = WindowManagerController.preferenceKey
        static let gestureGuidanceShown = GestureCoordinator.guidanceShownKey
    }

    private enum LoadResult {
        case missing
        case valid(AppSettingsSnapshot)
        case corrupt
        case unsafe
    }

    private let fileURL: URL
    private let preferences: UserDefaults
    private let logger = Logger(subsystem: LogSubsystem.name, category: "settings")
    private var refusedUnsafe = false
    private var current = AppSettingsSnapshot.empty
    private var lastWritten: AppSettingsSnapshot?

    var launchAtLoginIntent: (enabled: Bool?, bundleDigest: String?) {
        (current.launchAtLogin, current.launchAtLoginBundleDigest)
    }

    init(
        fileURL: URL? = nil,
        preferences: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) {
        self.fileURL = fileURL ?? Self.defaultFileURL(fileManager: fileManager)
        self.preferences = preferences
    }

    static func defaultFileURL(fileManager: FileManager = .default) -> URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser
        return appSupport
            .appendingPathComponent(AppDataLocation.folderName, isDirectory: true)
            .appendingPathComponent(fileName)
    }

    /// Reconciles `app-settings.json` with `UserDefaults` at launch, right after
    /// `LegacyDataMigration` and before any feature service reads its preferences.
    func bootstrap() {
        let diskResult = loadFromDisk()
        let diskSnapshot: AppSettingsSnapshot?
        let hadCorruptFile: Bool
        switch diskResult {
        case .unsafe:
            refusedUnsafe = true
            logger.error("Refused unsafe app settings file: operation=settings-bootstrap")
            return
        case .corrupt:
            logger.error("Ignoring corrupt app settings file: operation=settings-bootstrap")
            diskSnapshot = nil
            hadCorruptFile = true
        case .missing:
            diskSnapshot = nil
            hadCorruptFile = false
        case let .valid(snapshot):
            diskSnapshot = snapshot
            lastWritten = snapshot
            hadCorruptFile = false
        }

        let defaultsAlreadySynced = preferences.bool(forKey: Self.syncedMarkerKey)
        let merged = reconcile(diskSnapshot: diskSnapshot, defaultsAlreadySynced: defaultsAlreadySynced)
        current = merged
        if !defaultsAlreadySynced, diskSnapshot != nil || merged.hasAnySetting {
            preferences.set(true, forKey: Self.syncedMarkerKey)
        }

        if !hadCorruptFile, merged != diskSnapshot, merged.hasAnySetting || diskSnapshot != nil {
            persist(merged)
        }
    }

    /// Reads the latest non-argument-overridden preference values from `UserDefaults` and saves
    /// `app-settings.json` atomically when anything changed.
    func syncFromDefaultsAndSave() {
        guard !refusedUnsafe else { return }
        let updated = readSnapshotFromDefaults(base: current)
        current = updated
        if updated != lastWritten, updated.hasAnySetting || lastWritten != nil {
            persist(updated)
        }
    }

    /// Persists the Launch at Login intent paired with the standardized bundle digest.
    func recordLaunchAtLogin(_ enabled: Bool, bundleDigest: String?) {
        guard !refusedUnsafe else { return }
        var updated = readSnapshotFromDefaults(base: current)
        updated.launchAtLogin = enabled
        updated.launchAtLoginBundleDigest = bundleDigest
        current = updated
        if updated != lastWritten {
            persist(updated)
        }
    }

    /// Synchronously captures any live `defaults write` updates and flushes `app-settings.json`
    /// during graceful shutdown or termination signals.
    func flush() {
        syncFromDefaultsAndSave()
    }

    // MARK: - Reconciliation

    private func reconcile(
        diskSnapshot: AppSettingsSnapshot?,
        defaultsAlreadySynced: Bool
    ) -> AppSettingsSnapshot {
        if defaultsAlreadySynced {
            return readSnapshotFromDefaults(base: diskSnapshot ?? .empty)
        }

        // Fresh domain or wiped `UserDefaults`: replay missing values from `app-settings.json`
        // while keeping any value already present in persistent `UserDefaults` (for example from
        // pre-upgrade installs, `LegacyDataMigration`, or pre-launch `defaults write`).
        let base = diskSnapshot ?? .empty
        var merged = AppSettingsSnapshot.empty
        merged.launchAtLogin = base.launchAtLogin
        merged.launchAtLoginBundleDigest = base.launchAtLoginBundleDigest

        let appFromDefaults = persistentHotkey(forKey: DefaultsKey.applicationShortcut)
        let clipFromDefaults = persistentHotkey(forKey: DefaultsKey.clipboardShortcut)
        merged.applicationShortcut = replayString(
            key: DefaultsKey.applicationShortcut,
            fromDefaults: appFromDefaults,
            fromDisk: base.applicationShortcut
        )
        let candidateClip: String? = if let clipFromDefaults {
            clipFromDefaults
        } else if let diskClip = base.clipboardShortcut, diskClip != merged.applicationShortcut {
            diskClip
        } else {
            nil
        }
        merged.clipboardShortcut = replayString(
            key: DefaultsKey.clipboardShortcut,
            fromDefaults: clipFromDefaults,
            fromDisk: candidateClip
        )
        merged.clipboardCapturePaused = replayBool(
            key: DefaultsKey.clipboardCapturePaused,
            fromDisk: base.clipboardCapturePaused
        )
        merged.uninstallEnabled = replayBool(
            key: DefaultsKey.uninstallEnabled,
            fromDisk: base.uninstallEnabled
        )
        merged.windowManagerTiling = replayBool(
            key: DefaultsKey.windowManagerTiling,
            fromDisk: base.windowManagerTiling
        )
        merged.gestureGuidanceShown = replayBool(
            key: DefaultsKey.gestureGuidanceShown,
            fromDisk: base.gestureGuidanceShown
        )
        return merged
    }

    private func readSnapshotFromDefaults(base: AppSettingsSnapshot) -> AppSettingsSnapshot {
        var next = base
        if !isOverriddenByArguments(DefaultsKey.applicationShortcut) {
            next.applicationShortcut = persistentHotkey(forKey: DefaultsKey.applicationShortcut)
        }
        if !isOverriddenByArguments(DefaultsKey.clipboardShortcut) {
            let clip = persistentHotkey(forKey: DefaultsKey.clipboardShortcut)
            next.clipboardShortcut = clip == next.applicationShortcut ? nil : clip
        }
        if !isOverriddenByArguments(DefaultsKey.clipboardCapturePaused) {
            next.clipboardCapturePaused = persistentBool(forKey: DefaultsKey.clipboardCapturePaused)
        }
        if !isOverriddenByArguments(DefaultsKey.uninstallEnabled) {
            next.uninstallEnabled = persistentBool(forKey: DefaultsKey.uninstallEnabled)
        }
        if !isOverriddenByArguments(DefaultsKey.windowManagerTiling) {
            next.windowManagerTiling = persistentBool(forKey: DefaultsKey.windowManagerTiling)
        }
        if !isOverriddenByArguments(DefaultsKey.gestureGuidanceShown) {
            next.gestureGuidanceShown = persistentBool(forKey: DefaultsKey.gestureGuidanceShown)
        }
        return next
    }

    private func replayString(key: String, fromDefaults: String?, fromDisk: String?) -> String? {
        if isOverriddenByArguments(key) {
            return fromDisk
        }
        if let fromDefaults {
            return fromDefaults
        }
        if let fromDisk {
            preferences.set(fromDisk, forKey: key)
            return fromDisk
        }
        return nil
    }

    private func replayBool(key: String, fromDisk: Bool?) -> Bool? {
        if isOverriddenByArguments(key) {
            return fromDisk
        }
        if let existing = persistentBool(forKey: key) {
            return existing
        }
        if let fromDisk {
            preferences.set(fromDisk, forKey: key)
            return fromDisk
        }
        return nil
    }

    private func isOverriddenByArguments(_ key: String) -> Bool {
        preferences.volatileDomain(forName: UserDefaults.argumentDomain)[key] != nil
    }

    private func persistentHotkey(forKey key: String) -> String? {
        guard !isOverriddenByArguments(key),
              let raw = preferences.string(forKey: key),
              HotkeyPreset(rawValue: raw) != nil
        else { return nil }
        return raw
    }

    private func persistentBool(forKey key: String) -> Bool? {
        guard !isOverriddenByArguments(key), preferences.object(forKey: key) != nil else { return nil }
        return preferences.bool(forKey: key)
    }

    // MARK: - Disk I/O

    private func loadFromDisk() -> LoadResult {
        let data: Data
        switch PrivateFileStore.read(from: fileURL, maxBytes: AppSettingsSnapshot.Limit.maxBytes) {
        case .missing: return .missing
        case .unsafe: return .unsafe
        case let .loaded(loaded): data = loaded
        }
        guard let snapshot = AppSettingsSnapshot.decode(from: data) else {
            return .corrupt
        }
        return .valid(snapshot)
    }

    private func persist(_ snapshot: AppSettingsSnapshot) {
        guard !refusedUnsafe, let data = snapshot.encode() else { return }
        switch PrivateFileStore.write(
            data,
            to: fileURL,
            tempPrefix: AppSettingsSnapshot.Limit.tempPrefix,
            maxBytes: AppSettingsSnapshot.Limit.maxBytes
        ) {
        case .written:
            lastWritten = snapshot
            if !preferences.bool(forKey: Self.syncedMarkerKey) {
                preferences.set(true, forKey: Self.syncedMarkerKey)
            }
        case .unsafe:
            refusedUnsafe = true
            logger.error("Refused unsafe app settings path: operation=settings-save")
        case .failed:
            logger.error("Failed to save app settings: operation=settings-save")
        }
    }
}
