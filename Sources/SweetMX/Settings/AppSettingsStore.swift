// Hardened atomic persistence coordinator for SweetMX app-level feature settings.
//
// Owns the `app-settings.json` lifecycle (`0700` dir, `0600` file via `WMPlatform.PrivateFileStore`),
// corrupt/unsafe file FSM states, and `UserDefaults.didChangeNotification` mirroring, delegating
// schema validation to `AppSettingsSnapshot` and preference merging to `AppSettingsReconciler`.

import Foundation
import OSLog
import WMPlatform

/// Synchronizes `app-settings.json` with `UserDefaults` and `LoginItemMenu` using `PrivateFileStore`.
final class AppSettingsStore {
    static let fileName = "app-settings.json"
    /// Temp-file prefix used for atomic same-directory replacement via `PrivateFileStore`.
    static let tempPrefix = ".app-settings-"
    /// Marker recorded in `UserDefaults` once a domain has been reconciled with `app-settings.json`.
    /// Distinguishes an individual `defaults delete com.sagmans.sweetmx Uninstall.enabled` (marker
    /// stays set, so the deletion is honored) from a full domain reset or fresh Mac (marker is
    /// absent, so every persisted setting replays from `app-settings.json`).
    static let syncedMarkerKey = "AppSettings.synced"

    private enum PersistenceState {
        /// Normal write mode; `lastWritten` is nil before any disk read or save so blank installs stay silent.
        case active(lastWritten: AppSettingsSnapshot?)
        /// Preserves a corrupt file on disk across no-op syncs/flushes until a setting actually
        /// changes away from `baseline`, at which point a clean valid file replaces it.
        case preserveCorruptUntilChange(baseline: AppSettingsSnapshot)
        /// Terminal fail-closed state for the session after `PrivateFileStore` flags an unsafe path.
        case refusedUnsafe
    }

    private let fileURL: URL
    private let preferences: UserDefaults
    private let reconciler: AppSettingsReconciler
    private let logger = Logger(subsystem: LogSubsystem.name, category: "settings")
    private var persistence: PersistenceState = .active(lastWritten: nil)
    private var current = AppSettingsSnapshot.empty
    /// True when unsynced bootstrap skipped replaying at least one saved disk setting due to a
    /// command-line argument override, deferring `syncedMarkerKey` until a normal launch replays it.
    private var hasDeferredDiskReplay = false
    private var defaultsObserver: NSObjectProtocol?

    /// Current persisted Launch at Login intent and bundle digest without exposing mutable snapshot state.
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
        reconciler = AppSettingsReconciler(preferences: preferences)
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
            // Fail closed: skip registering defaults observers when the backing path cannot be trusted.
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
        let result = reconciler.reconcile(base: diskSnapshot ?? .empty, replayFromDisk: !defaultsAlreadySynced)
        current = result.snapshot
        hasDeferredDiskReplay = result.deferredReplay

        if !defaultsAlreadySynced, !result.deferredReplay, diskSnapshot != nil || result.snapshot.hasAnySetting {
            preferences.set(true, forKey: Self.syncedMarkerKey)
        }

        if isCorrupt {
            persistence = .preserveCorruptUntilChange(baseline: result.snapshot)
        } else if result.snapshot != diskSnapshot, result.snapshot.hasAnySetting || diskSnapshot != nil {
            persist(result.snapshot)
        }

        observeDefaultsChanges()
    }

    /// Reads the latest non-argument-overridden preference values from `UserDefaults` and saves
    /// `app-settings.json` atomically when anything changed.
    func syncFromDefaultsAndSave() {
        let updated = reconciler.reconcile(base: current, replayFromDisk: false).snapshot
        current = updated
        persistIfNeeded(updated)
    }

    /// Persists the Launch at Login intent paired with the standardized bundle digest.
    func recordLaunchAtLogin(_ enabled: Bool, bundleDigest: String?) {
        var updated = reconciler.reconcile(base: current, replayFromDisk: false).snapshot
        updated.launchAtLogin = enabled
        updated.launchAtLoginBundleDigest = bundleDigest
        current = updated
        persistIfNeeded(updated, forceWhenEmpty: true)
    }

    // MARK: - Observation & Disk I/O

    /// Observes on the posting thread (`queue: nil`) and hops to main only when needed so main-thread
    /// writes mirror immediately while off-thread `UserDefaults` updates stay `MainActor`-isolated.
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

    /// Skips unchanged snapshots; `forceWhenEmpty` lets explicit Launch at Login state persist alone.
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
            tempPrefix: Self.tempPrefix,
            maxBytes: AppSettingsSnapshot.Limit.maxBytes
        ) {
        case .written:
            persistence = .active(lastWritten: snapshot)
            // Defer the synced marker if a CLI argument skipped disk replay so the next normal launch replays it.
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
