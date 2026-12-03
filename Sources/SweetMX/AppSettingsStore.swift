// Hardened atomic persistence for SweetMX app-level feature settings.
//
// Stores all non-TOML feature configuration (App Search & Clipboard History shortcuts, clipboard
// capture pause, App Uninstall toggle, Window Manager toggle, trackpad gesture guidance state, and
// Launch at Login intent) in `~/Library/Application Support/SweetMX/app-settings.json` (`0700` dir,
// `0600` file via `WMPlatform.PrivateFileStore`). Observes `UserDefaults.didChangeNotification` so
// settings mirror automatically without subsystem callbacks while staying bidirectionally
// compatible with `defaults write`, `defaults delete <key>`, launch arguments, and
// `LegacyDataMigration`.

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
        static let bundlePathExtension = "app"
        static let hexByteFormat = "%02x"
        static let asciiZero: UInt8 = 0x30
        static let asciiNine: UInt8 = 0x39
        static let asciiLowerA: UInt8 = 0x61
        static let asciiLowerF: UInt8 = 0x66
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
              bundleURL.pathExtension.lowercased() == Limit.bundlePathExtension
        else { return nil }
        let path = bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
        guard !path.isEmpty else { return nil }
        let digest = SHA256.hash(data: Data(path.utf8))
        return digest.map { String(format: Limit.hexByteFormat, $0) }.joined()
    }

    private static func isValidDigest(_ value: String) -> Bool {
        value.utf8.count == Limit.bundleDigestLength
            && value.utf8.allSatisfy { byte in
                (byte >= Limit.asciiZero && byte <= Limit.asciiNine)
                    || (byte >= Limit.asciiLowerA && byte <= Limit.asciiLowerF)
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

    private struct SyncContext {
        let replayFromDisk: Bool
        var deferredReplay = false
    }

    private enum PersistenceState {
        case active(lastWritten: AppSettingsSnapshot?)
        /// Preserves a corrupt file on disk across no-op syncs/flushes until a setting actually
        /// changes away from `baseline`, at which point a clean valid file replaces it.
        case preserveCorruptUntilChange(baseline: AppSettingsSnapshot)
        case refusedUnsafe
    }

    private let fileURL: URL
    private let preferences: UserDefaults
    private let logger = Logger(subsystem: LogSubsystem.name, category: "settings")
    private var persistence: PersistenceState = .active(lastWritten: nil)
    private var current = AppSettingsSnapshot.empty
    /// True when unsynced bootstrap skipped replaying at least one saved disk setting due to a
    /// command-line argument override, deferring `syncedMarkerKey` until a normal launch replays it.
    private var hasDeferredDiskReplay = false
    private var defaultsObserver: NSObjectProtocol?

    var launchAtLoginIntent: (enabled: Bool?, bundleDigest: String?) {
        (current.launchAtLogin, current.launchAtLoginBundleDigest)
    }

    init(
        fileURL: URL? = nil,
        preferences: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) {
        self.fileURL = fileURL ?? AppDataLocation.directoryURL(fileManager: fileManager).appendingPathComponent(Self.fileName)
        self.preferences = preferences
    }

    isolated deinit {
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
    }

    /// Reconciles `app-settings.json` with `UserDefaults` at launch, right after
    /// `LegacyDataMigration` and before any feature service reads its preferences.
    func bootstrap() {
        let diskSnapshot: AppSettingsSnapshot?
        let isCorrupt: Bool
        switch PrivateFileStore.readDecoded(
            from: fileURL,
            maxBytes: AppSettingsSnapshot.Limit.maxBytes,
            decode: AppSettingsSnapshot.decode(from:)
        ) {
        case .unsafe:
            persistence = .refusedUnsafe
            logger.error("Refused unsafe app settings file: operation=settings-bootstrap")
            return
        case .corrupt:
            logger.error("Ignoring corrupt app settings file: operation=settings-bootstrap")
            diskSnapshot = nil
            isCorrupt = true
        case .missing:
            diskSnapshot = nil
            isCorrupt = false
        case let .valid(snapshot):
            diskSnapshot = snapshot
            persistence = .active(lastWritten: snapshot)
            isCorrupt = false
        }

        let defaultsAlreadySynced = preferences.bool(forKey: Self.syncedMarkerKey)
        var syncContext = SyncContext(replayFromDisk: !defaultsAlreadySynced)
        let merged = syncFromDefaults(base: diskSnapshot ?? .empty, context: &syncContext)
        current = merged
        hasDeferredDiskReplay = syncContext.deferredReplay

        if !defaultsAlreadySynced, !syncContext.deferredReplay, diskSnapshot != nil || merged.hasAnySetting {
            preferences.set(true, forKey: Self.syncedMarkerKey)
        }

        if isCorrupt {
            persistence = .preserveCorruptUntilChange(baseline: merged)
        } else if merged != diskSnapshot, merged.hasAnySetting || diskSnapshot != nil {
            persist(merged)
        }

        observeDefaultsChanges()
    }

    /// Reads the latest non-argument-overridden preference values from `UserDefaults` and saves
    /// `app-settings.json` atomically when anything changed.
    func syncFromDefaultsAndSave() {
        var syncContext = SyncContext(replayFromDisk: false)
        let updated = syncFromDefaults(base: current, context: &syncContext)
        current = updated
        persistIfNeeded(updated)
    }

    /// Persists the Launch at Login intent paired with the standardized bundle digest.
    func recordLaunchAtLogin(_ enabled: Bool, bundleDigest: String?) {
        var syncContext = SyncContext(replayFromDisk: false)
        var updated = syncFromDefaults(base: current, context: &syncContext)
        updated.launchAtLogin = enabled
        updated.launchAtLoginBundleDigest = bundleDigest
        current = updated
        persistIfNeeded(updated, forceWhenEmpty: true)
    }

    // MARK: - Reconciliation & Observation

    private func observeDefaultsChanges() {
        guard defaultsObserver == nil else { return }
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: preferences,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.syncFromDefaultsAndSave() }
            } else {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated { self?.syncFromDefaultsAndSave() }
                }
            }
        }
    }

    private func syncFromDefaults(
        base: AppSettingsSnapshot,
        context: inout SyncContext
    ) -> AppSettingsSnapshot {
        var next = AppSettingsSnapshot.empty
        next.launchAtLogin = base.launchAtLogin
        next.launchAtLoginBundleDigest = base.launchAtLoginBundleDigest

        next.applicationShortcut = syncValue(
            key: DefaultsKey.applicationShortcut,
            fromDisk: base.applicationShortcut,
            context: &context,
            read: persistentHotkey(forKey:),
            write: { preferences.set($0, forKey: $1) }
        )

        let clipboardArgOverridden = isOverriddenByArguments(DefaultsKey.clipboardShortcut)
        let diskClipboard = (!clipboardArgOverridden && base.clipboardShortcut == next.applicationShortcut)
            ? nil
            : base.clipboardShortcut
        let resolvedClipboard = syncValue(
            key: DefaultsKey.clipboardShortcut,
            fromDisk: diskClipboard,
            context: &context,
            read: persistentHotkey(forKey:),
            write: { preferences.set($0, forKey: $1) }
        )
        if let app = next.applicationShortcut, app == resolvedClipboard {
            if clipboardArgOverridden {
                next.applicationShortcut = base.applicationShortcut == resolvedClipboard ? nil : base.applicationShortcut
                next.clipboardShortcut = resolvedClipboard
            } else {
                next.clipboardShortcut = nil
            }
        } else {
            next.clipboardShortcut = resolvedClipboard
        }

        next.clipboardCapturePaused = syncValue(
            key: DefaultsKey.clipboardCapturePaused,
            fromDisk: base.clipboardCapturePaused,
            context: &context,
            read: persistentBool(forKey:),
            write: { preferences.set($0, forKey: $1) }
        )
        next.uninstallEnabled = syncValue(
            key: DefaultsKey.uninstallEnabled,
            fromDisk: base.uninstallEnabled,
            context: &context,
            read: persistentBool(forKey:),
            write: { preferences.set($0, forKey: $1) }
        )
        next.windowManagerTiling = syncValue(
            key: DefaultsKey.windowManagerTiling,
            fromDisk: base.windowManagerTiling,
            context: &context,
            read: persistentBool(forKey:),
            write: { preferences.set($0, forKey: $1) }
        )
        next.gestureGuidanceShown = syncValue(
            key: DefaultsKey.gestureGuidanceShown,
            fromDisk: base.gestureGuidanceShown,
            context: &context,
            read: persistentBool(forKey:),
            write: { preferences.set($0, forKey: $1) }
        )
        return next
    }

    private func syncValue<Value>(
        key: String,
        fromDisk: Value?,
        context: inout SyncContext,
        read: (String) -> Value?,
        write: (Value, String) -> Void
    ) -> Value? {
        if isOverriddenByArguments(key) {
            if context.replayFromDisk, fromDisk != nil {
                context.deferredReplay = true
            }
            return fromDisk
        }
        if let existing = read(key) {
            return existing
        }
        if context.replayFromDisk, let fromDisk {
            write(fromDisk, key)
            return fromDisk
        }
        return nil
    }

    private func isOverriddenByArguments(_ key: String) -> Bool {
        preferences.volatileDomain(forName: UserDefaults.argumentDomain)[key] != nil
    }

    private func persistentHotkey(forKey key: String) -> String? {
        guard let raw = preferences.string(forKey: key),
              HotkeyPreset(rawValue: raw) != nil
        else { return nil }
        return raw
    }

    private func persistentBool(forKey key: String) -> Bool? {
        guard preferences.object(forKey: key) != nil else { return nil }
        return preferences.bool(forKey: key)
    }

    // MARK: - Disk I/O

    private func persistIfNeeded(_ snapshot: AppSettingsSnapshot, forceWhenEmpty: Bool = false) {
        switch persistence {
        case .refusedUnsafe:
            return
        case let .preserveCorruptUntilChange(baseline):
            guard snapshot != baseline else { return }
            persist(snapshot)
        case let .active(lastWritten):
            guard snapshot != lastWritten, forceWhenEmpty || snapshot.hasAnySetting || lastWritten != nil else {
                return
            }
            persist(snapshot)
        }
    }

    private func persist(_ snapshot: AppSettingsSnapshot) {
        if case .refusedUnsafe = persistence {
            return
        }
        guard let data = snapshot.encode() else {
            logger.error("Refused invalid app settings snapshot: operation=settings-save")
            return
        }
        switch PrivateFileStore.write(
            data,
            to: fileURL,
            tempPrefix: AppSettingsSnapshot.Limit.tempPrefix,
            maxBytes: AppSettingsSnapshot.Limit.maxBytes
        ) {
        case .written:
            persistence = .active(lastWritten: snapshot)
            if !hasDeferredDiskReplay, !preferences.bool(forKey: Self.syncedMarkerKey) {
                preferences.set(true, forKey: Self.syncedMarkerKey)
            }
        case .unsafe:
            persistence = .refusedUnsafe
            logger.error("Refused unsafe app settings path: operation=settings-save")
        case .failed:
            logger.error("Failed to save app settings: operation=settings-save")
        }
    }
}
