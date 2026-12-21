// Characterization tests for `AppSettingsStore` schema validation, defaults sync, and POSIX storage.

import Darwin
import Foundation
@testable import SweetMX
import WMPlatform
import XCTest

/// Characterization tests for `AppSettingsStore` and `AppSettingsSnapshot` locking in versioned
/// schema validation, bidirectional `UserDefaults` reconciliation, shortcut distinctness, launch
/// argument override deferral, corrupt/unsafe file FSM transitions, and `0700`/`0600` POSIX storage.
@MainActor
final class AppSettingsStoreTests: XCTestCase {
    @MainActor
    private enum Fixture {
        static let rootPrefix = "SweetMXAppSettingsTests-"
        static let nestedDirName = "PrivateData"
        static let validDigest = String(repeating: "a", count: AppSettingsSnapshot.Limit.bundleDigestLength)
        static let altDigest = String(repeating: "b", count: AppSettingsSnapshot.Limit.bundleDigestLength)
        static let badDigests = [
            String(repeating: "a", count: AppSettingsSnapshot.Limit.bundleDigestLength - 1),
            String(repeating: "A", count: AppSettingsSnapshot.Limit.bundleDigestLength),
            String(repeating: "g", count: AppSettingsSnapshot.Limit.bundleDigestLength),
        ]
        static let validFrame = ScratchpadFrame(relX: 0.25, relY: 0.5, width: 480, height: 360)
        static let updatedFrame = ScratchpadFrame(relX: 0.75, relY: 0.25, width: 640, height: 520)
        static let invalidFrame = ScratchpadFrame(relX: 1.5, relY: 0.5, width: 100, height: 100)
        static let corruptPayload = Data("{not valid json".utf8)
        static let permissionMask: mode_t = 0o777
        static let looseFileMode: NSNumber = 0o644
        static let appShortcutKey = HotkeyManager.preferenceKey(for: .application)
        static let clipShortcutKey = HotkeyManager.preferenceKey(for: .clipboard)
        static let padShortcutKey = HotkeyManager.preferenceKey(for: .scratchpad)
        static let unknownShortcut = "notARealPreset"
        static let bundleName = "SweetMXTest.app"
        static let symlinkBundleName = "SweetMXLink.app"
        static let plainFileName = "NotAnApp.txt"
        static let symlinkTargetName = "outside-target.json"
        static let sentinelPayload = Data("{\"untouched\":true}".utf8)
    }

    private var rootURL: URL!
    private var settingsDirURL: URL!
    private var fileURL: URL!
    private var suiteName: String!
    private var preferences: UserDefaults!
    private var savedArgumentDomain: [String: Any] = [:]

    override func setUp() async throws {
        try await super.setUp()
        rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(Fixture.rootPrefix)\(UUID().uuidString)", isDirectory: true)
        try createPrivateDirectory(rootURL)
        settingsDirURL = rootURL.appendingPathComponent(Fixture.nestedDirName, isDirectory: true)
        fileURL = settingsDirURL.appendingPathComponent(AppSettingsStore.fileName)
        suiteName = "SweetMXAppSettingsTests.\(UUID().uuidString)"
        preferences = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        savedArgumentDomain = preferences.volatileDomain(forName: UserDefaults.argumentDomain)
    }

    override func tearDown() async throws {
        if let suiteName, let preferences {
            preferences.setVolatileDomain(savedArgumentDomain, forName: UserDefaults.argumentDomain)
            preferences.removePersistentDomain(forName: suiteName)
        }
        if let rootURL {
            try? FileManager.default.removeItem(at: rootURL)
        }
        try await super.tearDown()
    }

    // MARK: - Snapshot Schema & Validation

    func testSnapshotRoundTripAndEmptyDefaults() throws {
        XCTAssertTrue(AppSettingsSnapshot.empty.isValid)
        XCTAssertFalse(AppSettingsSnapshot.empty.hasAnySetting)

        let populated = makePopulatedSnapshot()
        XCTAssertTrue(populated.isValid)
        XCTAssertTrue(populated.hasAnySetting)

        let data = try XCTUnwrap(populated.encode())
        let decoded = try XCTUnwrap(AppSettingsSnapshot.decode(from: data))
        XCTAssertEqual(decoded, populated)
    }

    private func snapshot(_ configure: (inout AppSettingsSnapshot) -> Void) -> AppSettingsSnapshot {
        var value = AppSettingsSnapshot.empty
        configure(&value)
        return value
    }

    func testSnapshotRejectsInvalidVersionShortcutsFrameDigestAndOversize() throws {
        var wrongVersion = AppSettingsSnapshot(
            version: AppSettingsSnapshot.currentVersion + 1, applicationShortcut: nil, clipboardShortcut: nil,
            scratchpadShortcut: nil, scratchpadFrame: nil, clipboardCapturePaused: true, uninstallEnabled: nil,
            windowManagerTiling: nil, gestureGuidanceShown: nil, updateCheckEnabled: nil,
            rankingTrackingPaused: nil, launchAtLogin: nil, launchAtLoginBundleDigest: nil
        )
        XCTAssertFalse(wrongVersion.isValid)
        XCTAssertNil(wrongVersion.encode())
        XCTAssertFalse(snapshot { $0.applicationShortcut = Fixture.unknownShortcut }.isValid)
        XCTAssertFalse(snapshot {
            $0.applicationShortcut = HotkeyPreset.commandSpace.rawValue
            $0.clipboardShortcut = HotkeyPreset.commandSpace.rawValue
        }.isValid)
        XCTAssertFalse(snapshot { $0.scratchpadFrame = Fixture.invalidFrame }.isValid)
        for badDigest in Fixture.badDigests {
            let bad = snapshot { $0.launchAtLoginBundleDigest = badDigest }
            XCTAssertFalse(bad.isValid)
            XCTAssertNil(bad.encode())
        }
        // Oversized payloads must fail before JSON parsing, and unknown versions must fail even if fields decode.
        XCTAssertNil(AppSettingsSnapshot.decode(from: Data(repeating: 0x20, count: AppSettingsSnapshot.Limit.maxBytes + 1)))
        wrongVersion.clipboardCapturePaused = nil
        XCTAssertNil(try AppSettingsSnapshot.decode(from: JSONEncoder().encode(wrongVersion)))
    }

    func testBundlePathDigestCanonicalizesSymlinksAndRejectsNonBundles() throws {
        let appURL = rootURL.appendingPathComponent(Fixture.bundleName, isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        let linkURL = rootURL.appendingPathComponent(Fixture.symlinkBundleName)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: appURL)

        let directDigest = try XCTUnwrap(AppSettingsSnapshot.bundlePathDigest(for: appURL))
        let linkedDigest = try XCTUnwrap(AppSettingsSnapshot.bundlePathDigest(for: linkURL))
        XCTAssertEqual(directDigest.utf8.count, AppSettingsSnapshot.Limit.bundleDigestLength)
        XCTAssertEqual(directDigest, linkedDigest)

        let nonAppURL = rootURL.appendingPathComponent(Fixture.plainFileName)
        XCTAssertNil(AppSettingsSnapshot.bundlePathDigest(for: nonAppURL))
        let webURL = try XCTUnwrap(URL(string: "https://example.com/SweetMX.app"))
        XCTAssertNil(AppSettingsSnapshot.bundlePathDigest(for: webURL))
    }

    // MARK: - Bidirectional Sync & Private POSIX Permissions

    func testBootstrapReplaysDiskSnapshotIntoFreshDefaultsAndSetsMarker() throws {
        let saved = makePopulatedSnapshot()
        try writePrivateSnapshot(saved)

        let store = makeStore()
        store.bootstrap()

        XCTAssertTrue(preferences.bool(forKey: AppSettingsStore.syncedMarkerKey))
        XCTAssertEqual(preferences.string(forKey: Fixture.appShortcutKey), saved.applicationShortcut)
        XCTAssertEqual(preferences.string(forKey: Fixture.clipShortcutKey), saved.clipboardShortcut)
        XCTAssertEqual(preferences.string(forKey: Fixture.padShortcutKey), saved.scratchpadShortcut)
        XCTAssertEqual(preferences.data(forKey: ScratchpadFrame.preferenceKey).flatMap(ScratchpadFrame.decode), Fixture.validFrame)
        XCTAssertEqual(preferences.object(forKey: ClipboardManager.capturePausedKey) as? Bool, true)
        XCTAssertEqual(preferences.object(forKey: UninstallSettings.preferenceKey) as? Bool, true)
        XCTAssertEqual(preferences.object(forKey: WindowManagerController.preferenceKey) as? Bool, true)
        XCTAssertEqual(preferences.object(forKey: GestureCoordinator.guidanceShownKey) as? Bool, true)
        XCTAssertEqual(preferences.object(forKey: UpdateController.enabledPreferenceKey) as? Bool, false)
        XCTAssertEqual(preferences.object(forKey: AppUsageStore.trackingPausedKey) as? Bool, true)
        XCTAssertEqual(store.launchAtLoginIntent.enabled, true)
        XCTAssertEqual(store.launchAtLoginIntent.bundleDigest, Fixture.validDigest)
    }

    func testBootstrapPersistsDefaultsWithPrivatePermissionsAndNoEmptyFile() throws {
        let emptyStore = makeStore()
        emptyStore.bootstrap()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertFalse(preferences.bool(forKey: AppSettingsStore.syncedMarkerKey))

        preferences.set(HotkeyPreset.commandShiftSpace.rawValue, forKey: Fixture.appShortcutKey)
        preferences.set(true, forKey: UninstallSettings.preferenceKey)
        preferences.set(Fixture.validFrame.encodedData(), forKey: ScratchpadFrame.preferenceKey)

        let store = makeStore()
        store.bootstrap()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: settingsDirURL.path), [AppSettingsStore.fileName])
        XCTAssertTrue(preferences.bool(forKey: AppSettingsStore.syncedMarkerKey))
        XCTAssertEqual(posixMode(at: settingsDirURL), PrivateFileStore.Limit.directoryMode)
        XCTAssertEqual(posixMode(at: fileURL), PrivateFileStore.Limit.fileMode)

        let persisted = try XCTUnwrap(readDiskSnapshot())
        XCTAssertEqual(persisted.applicationShortcut, HotkeyPreset.commandShiftSpace.rawValue)
        XCTAssertEqual(persisted.uninstallEnabled, true)
        XCTAssertEqual(persisted.scratchpadFrame, Fixture.validFrame)
    }

    func testSyncedMarkerHonorsSingleKeyDeletionWhileDomainResetReplaysDisk() throws {
        try writePrivateSnapshot(snapshot {
            $0.uninstallEnabled = true
            $0.clipboardCapturePaused = true
        })

        // Simulate an already-synced domain where the user ran `defaults delete` on one key.
        preferences.set(true, forKey: AppSettingsStore.syncedMarkerKey)
        preferences.set(true, forKey: ClipboardManager.capturePausedKey)
        do {
            makeStore().bootstrap()
            XCTAssertNil(preferences.object(forKey: UninstallSettings.preferenceKey))
            XCTAssertEqual(preferences.object(forKey: ClipboardManager.capturePausedKey) as? Bool, true)
            let afterDelete = try XCTUnwrap(readDiskSnapshot())
            XCTAssertNil(afterDelete.uninstallEnabled)
            XCTAssertEqual(afterDelete.clipboardCapturePaused, true)
        }

        // Simulate a full domain reset between launches (prior store torn down, marker gone).
        preferences.removePersistentDomain(forName: suiteName)
        makeStore().bootstrap()
        XCTAssertTrue(preferences.bool(forKey: AppSettingsStore.syncedMarkerKey))
        XCTAssertEqual(preferences.object(forKey: ClipboardManager.capturePausedKey) as? Bool, true)
    }

    func testShortcutDistinctnessDeduplicatesDefaultsAndIgnoresUnknownPresets() throws {
        try writePrivateSnapshot(snapshot {
            $0.applicationShortcut = HotkeyPreset.commandSpace.rawValue
            $0.clipboardShortcut = HotkeyPreset.optionSpace.rawValue
            $0.scratchpadShortcut = HotkeyPreset.commandOptionPeriod.rawValue
        })

        // Existing defaults win for slot 0; duplicate in slot 1 drops to keep snapshot valid;
        // unknown raw value in slot 2 falls back to disk replay when unsynced.
        preferences.set(HotkeyPreset.commandF1.rawValue, forKey: Fixture.appShortcutKey)
        preferences.set(HotkeyPreset.commandF1.rawValue, forKey: Fixture.clipShortcutKey)
        preferences.set(Fixture.unknownShortcut, forKey: Fixture.padShortcutKey)
        makeStore().bootstrap()

        let persisted = try XCTUnwrap(readDiskSnapshot())
        XCTAssertTrue(persisted.isValid)
        XCTAssertEqual(persisted.applicationShortcut, HotkeyPreset.commandF1.rawValue)
        XCTAssertNil(persisted.clipboardShortcut)
        XCTAssertEqual(persisted.scratchpadShortcut, HotkeyPreset.commandOptionPeriod.rawValue)
    }

    func testDefaultsNotificationAndRecordLaunchAtLoginPersistUpdates() throws {
        let store = makeStore()
        store.bootstrap()

        preferences.set(true, forKey: WindowManagerController.preferenceKey)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: preferences)

        let afterNotification = try XCTUnwrap(readDiskSnapshot())
        XCTAssertEqual(afterNotification.windowManagerTiling, true)

        store.recordLaunchAtLogin(false, bundleDigest: Fixture.altDigest)
        let afterLoginRecord = try XCTUnwrap(readDiskSnapshot())
        XCTAssertEqual(afterLoginRecord.launchAtLogin, false)
        XCTAssertEqual(afterLoginRecord.launchAtLoginBundleDigest, Fixture.altDigest)
        XCTAssertEqual(store.launchAtLoginIntent.enabled, false)
        XCTAssertEqual(store.launchAtLoginIntent.bundleDigest, Fixture.altDigest)
    }

    // MARK: - Argument-Domain Override Precedence

    func testArgumentOverridesDeferReplayAndPreserveDiskValuesAndDistinctShortcuts() throws {
        var saved = AppSettingsSnapshot.empty
        saved.applicationShortcut = HotkeyPreset.commandSpace.rawValue
        saved.clipboardShortcut = HotkeyPreset.optionSpace.rawValue
        saved.windowManagerTiling = true
        saved.scratchpadFrame = Fixture.validFrame
        try writePrivateSnapshot(saved)

        // Launch arguments override windowManagerTiling and applicationShortcut transiently;
        // clipboardShortcut in defaults collides with the arg-claimed disk binding for app search.
        preferences.setVolatileDomain(
            [
                WindowManagerController.preferenceKey: false,
                Fixture.appShortcutKey: HotkeyPreset.commandF2.rawValue,
            ],
            forName: UserDefaults.argumentDomain
        )
        preferences.set(HotkeyPreset.commandSpace.rawValue, forKey: Fixture.clipShortcutKey)

        do {
            let overriddenStore = makeStore()
            overriddenStore.bootstrap()

            // Deferred replay prevents marking the domain synced while an argument masked a saved key.
            XCTAssertFalse(preferences.bool(forKey: AppSettingsStore.syncedMarkerKey))
            XCTAssertEqual(preferences.bool(forKey: WindowManagerController.preferenceKey), false)
            XCTAssertEqual(preferences.data(forKey: ScratchpadFrame.preferenceKey).flatMap(ScratchpadFrame.decode), Fixture.validFrame)

            // Persisted snapshot keeps the disk values for arg-overridden keys and falls back slot 1
            // to its own distinct disk binding (`optionSpace`) when defaults collided with `argClaimed`.
            let persistedDuringOverride = try XCTUnwrap(readDiskSnapshot())
            XCTAssertEqual(persistedDuringOverride.windowManagerTiling, true)
            XCTAssertEqual(persistedDuringOverride.applicationShortcut, HotkeyPreset.commandSpace.rawValue)
            XCTAssertEqual(persistedDuringOverride.clipboardShortcut, HotkeyPreset.optionSpace.rawValue)

            // Even saving another change during deferred replay must not prematurely set syncedMarkerKey.
            preferences.set(Fixture.updatedFrame.encodedData(), forKey: ScratchpadFrame.preferenceKey)
            overriddenStore.syncFromDefaultsAndSave()
            XCTAssertFalse(preferences.bool(forKey: AppSettingsStore.syncedMarkerKey))
        }

        // Next normal launch (arguments cleared) replays the previously masked disk value and marks synced.
        preferences.setVolatileDomain(savedArgumentDomain, forName: UserDefaults.argumentDomain)
        let normalStore = makeStore()
        normalStore.bootstrap()

        XCTAssertTrue(preferences.bool(forKey: AppSettingsStore.syncedMarkerKey))
        XCTAssertEqual(preferences.object(forKey: WindowManagerController.preferenceKey) as? Bool, true)
        XCTAssertEqual(preferences.string(forKey: Fixture.appShortcutKey), HotkeyPreset.commandSpace.rawValue)
    }

    // MARK: - Corrupt & Unsafe File FSM

    func testCorruptFilePreservedAcrossNoOpSyncUntilSettingChanges() throws {
        try createPrivateDirectory(settingsDirURL)
        writePrivateData(Fixture.corruptPayload)

        let store = makeStore()
        store.bootstrap()

        // No-op sync must preserve the corrupt bytes on disk instead of clobbering user data.
        store.syncFromDefaultsAndSave()
        XCTAssertEqual(try Data(contentsOf: fileURL), Fixture.corruptPayload)

        // A real setting change transitions out of `.preserveCorruptUntilChange` and writes valid JSON.
        preferences.set(true, forKey: UninstallSettings.preferenceKey)
        store.syncFromDefaultsAndSave()

        let recovered = try XCTUnwrap(readDiskSnapshot())
        XCTAssertEqual(recovered.uninstallEnabled, true)
        XCTAssertTrue(preferences.bool(forKey: AppSettingsStore.syncedMarkerKey))
    }

    func testRefusedUnsafeSymlinkAndLoosePermissionsNeverReadOrOverwrite() throws {
        try createPrivateDirectory(settingsDirURL)
        let outsideTarget = rootURL.appendingPathComponent(Fixture.symlinkTargetName)
        try Fixture.sentinelPayload.write(to: outsideTarget)
        try FileManager.default.createSymbolicLink(at: fileURL, withDestinationURL: outsideTarget)

        let symlinkStore = makeStore()
        symlinkStore.bootstrap()
        XCTAssertFalse(preferences.bool(forKey: AppSettingsStore.syncedMarkerKey))

        preferences.set(true, forKey: UninstallSettings.preferenceKey)
        symlinkStore.syncFromDefaultsAndSave()
        symlinkStore.recordLaunchAtLogin(true, bundleDigest: Fixture.validDigest)

        XCTAssertEqual(try Data(contentsOf: outsideTarget), Fixture.sentinelPayload)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: fileURL.path)[.type] as? FileAttributeType, .typeSymbolicLink)

        // Replace with a loose-permission regular file (0644): bootstrap must also refuse it.
        try FileManager.default.removeItem(at: fileURL)
        try makePopulatedSnapshot().encode()?.write(to: fileURL)
        try FileManager.default.setAttributes([.posixPermissions: Fixture.looseFileMode], ofItemAtPath: fileURL.path)

        let looseStore = makeStore()
        looseStore.bootstrap()
        XCTAssertFalse(preferences.bool(forKey: AppSettingsStore.syncedMarkerKey))
        XCTAssertNil(looseStore.launchAtLoginIntent.enabled)

        // Transitioning to unsafe after a clean bootstrap refuses future writes and latches `.refusedUnsafe`.
        try FileManager.default.removeItem(at: fileURL)
        preferences.removeObject(forKey: UninstallSettings.preferenceKey)
        let activeStore = makeStore()
        activeStore.bootstrap()
        try FileManager.default.createSymbolicLink(at: fileURL, withDestinationURL: outsideTarget)

        preferences.set(true, forKey: ClipboardManager.capturePausedKey)
        activeStore.syncFromDefaultsAndSave()
        XCTAssertEqual(try Data(contentsOf: outsideTarget), Fixture.sentinelPayload)

        try FileManager.default.removeItem(at: fileURL)
        preferences.set(false, forKey: ClipboardManager.capturePausedKey)
        activeStore.syncFromDefaultsAndSave()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    // MARK: - Helpers

    private func makeStore() -> AppSettingsStore {
        AppSettingsStore(fileURL: fileURL, preferences: preferences)
    }

    private func createPrivateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: PrivateFileStore.Limit.directoryMode]
        )
    }

    private func makePopulatedSnapshot() -> AppSettingsSnapshot {
        var snapshot = AppSettingsSnapshot.empty
        snapshot.applicationShortcut = HotkeyPreset.commandSpace.rawValue
        snapshot.clipboardShortcut = HotkeyPreset.optionSpace.rawValue
        snapshot.scratchpadShortcut = HotkeyPreset.commandOptionPeriod.rawValue
        snapshot.scratchpadFrame = Fixture.validFrame
        snapshot.clipboardCapturePaused = true
        snapshot.uninstallEnabled = true
        snapshot.windowManagerTiling = true
        snapshot.gestureGuidanceShown = true
        snapshot.updateCheckEnabled = false
        snapshot.rankingTrackingPaused = true
        snapshot.launchAtLogin = true
        snapshot.launchAtLoginBundleDigest = Fixture.validDigest
        return snapshot
    }

    private func writePrivateSnapshot(_ snapshot: AppSettingsSnapshot) throws {
        try writePrivateData(XCTUnwrap(snapshot.encode()))
    }

    private func writePrivateData(_ data: Data) {
        let outcome = PrivateFileStore.write(
            data, to: fileURL,
            tempPrefix: AppSettingsStore.tempPrefix, maxBytes: AppSettingsSnapshot.Limit.maxBytes
        )
        XCTAssertEqual(outcome, .written)
    }

    private func readDiskSnapshot() -> AppSettingsSnapshot? {
        guard case let .valid(snapshot) = PrivateFileStore.readDecoded(
            from: fileURL, maxBytes: AppSettingsSnapshot.Limit.maxBytes, decode: AppSettingsSnapshot.decode(from:)
        ) else { return nil }
        return snapshot
    }

    private func posixMode(at url: URL) -> mode_t? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return info.st_mode & Fixture.permissionMask
    }
}
