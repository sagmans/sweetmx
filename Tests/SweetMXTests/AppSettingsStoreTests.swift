// Characterization tests for `AppSettingsStore` schema validation, defaults sync, and POSIX storage.

import Darwin
import Foundation
@testable import SweetMX
import WMCore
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
        static let clockShortcutKey = HotkeyManager.preferenceKey(for: .worldClock)
        static let unknownShortcut = "notARealPreset"
        static let validWorldClockCities = ["istanbul", "bursa", "san-francisco", "new-york", "london"]
        static let updatedWorldClockCities = ["istanbul", "san-francisco"]
        static let maxWorldClockCities = [
            "istanbul", "bursa", "san-francisco", "new-york", "london",
            "tokyo", "berlin", "paris", "seoul", "sydney",
        ]
        static let overLimitWorldClockCities = maxWorldClockCities + ["oslo"]
        static let duplicateWorldClockCities = ["istanbul", "bursa", "istanbul"]
        static let validHomeCity = "istanbul"
        static let updatedHomeCity = "san-francisco"
        static let maxSlugLength = 64
        static let maxLengthCity = String(repeating: "a", count: maxSlugLength)
        static let oversizedCity = String(repeating: "a", count: maxSlugLength + 1)
        static let unknownCatalogCity = "not-a-real-city"
        static let invalidWorldClockCityIDs = [
            "", "-istanbul", "istanbul-", "-", "san--francisco", "Istanbul",
            "san_francisco", "san francisco", "zurich!", "zürich", oversizedCity,
            unknownCatalogCity,
        ]
        static let legacyV1JSON = Data(
            """
            {"applicationShortcut":"commandSpace","clipboardCapturePaused":true,"version":1}
            """.utf8
        )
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
        XCTAssertNil(AppSettingsSnapshot.empty.worldClockShortcut)
        XCTAssertNil(AppSettingsSnapshot.empty.worldClockCities)
        XCTAssertNil(AppSettingsSnapshot.empty.worldClockHomeCity)

        XCTAssertTrue(snapshot { $0.worldClockShortcut = HotkeyPreset.commandOptionComma.rawValue }.hasAnySetting)
        XCTAssertTrue(snapshot { $0.worldClockCities = [] }.hasAnySetting)
        XCTAssertTrue(snapshot { $0.worldClockHomeCity = Fixture.validHomeCity }.hasAnySetting)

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
            scratchpadShortcut: nil, worldClockShortcut: nil, scratchpadFrame: nil, clipboardCapturePaused: true,
            uninstallEnabled: nil, windowManagerTiling: nil, gestureGuidanceShown: nil, updateCheckEnabled: nil,
            rankingTrackingPaused: nil, worldClockCities: nil, worldClockHomeCity: nil, launchAtLogin: nil,
            launchAtLoginBundleDigest: nil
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

    func testWorldClockBackwardsCompatibleV1DecodeAndCityValidation() throws {
        let legacy = try XCTUnwrap(AppSettingsSnapshot.decode(from: Fixture.legacyV1JSON))
        XCTAssertEqual(legacy.version, AppSettingsSnapshot.currentVersion)
        XCTAssertEqual(legacy.applicationShortcut, HotkeyPreset.commandSpace.rawValue)
        XCTAssertEqual(legacy.clipboardCapturePaused, true)
        XCTAssertNil(legacy.worldClockShortcut)
        XCTAssertNil(legacy.worldClockCities)
        XCTAssertNil(legacy.worldClockHomeCity)

        for validSlug in Fixture.validWorldClockCities + ["a", "city-2", Fixture.maxLengthCity] {
            XCTAssertTrue(WorldClockCatalog.isValidSlugFormat(validSlug), validSlug)
        }
        for validCity in Fixture.validWorldClockCities {
            XCTAssertTrue(AppSettingsSnapshot.isValidWorldClockCityID(validCity), validCity)
        }
        for invalidCity in Fixture.invalidWorldClockCityIDs {
            XCTAssertFalse(AppSettingsSnapshot.isValidWorldClockCityID(invalidCity), invalidCity)
            let badHome = snapshot { $0.worldClockHomeCity = invalidCity }
            XCTAssertFalse(badHome.isValid)
            XCTAssertNil(badHome.encode())
            let badList = snapshot { $0.worldClockCities = [Fixture.validHomeCity, invalidCity] }
            XCTAssertFalse(badList.isValid)
            XCTAssertNil(badList.encode())
        }

        let maxList = snapshot { $0.worldClockCities = Fixture.maxWorldClockCities }
        XCTAssertTrue(maxList.isValid)
        XCTAssertEqual(try AppSettingsSnapshot.decode(from: XCTUnwrap(maxList.encode())), maxList)

        let emptyList = snapshot { $0.worldClockCities = [] }
        XCTAssertTrue(emptyList.isValid)
        XCTAssertEqual(try AppSettingsSnapshot.decode(from: XCTUnwrap(emptyList.encode())), emptyList)

        for invalidCities in [Fixture.overLimitWorldClockCities, Fixture.duplicateWorldClockCities] {
            let invalid = snapshot { $0.worldClockCities = invalidCities }
            XCTAssertFalse(invalid.isValid)
            XCTAssertNil(invalid.encode())
            XCTAssertNil(try AppSettingsSnapshot.decode(from: JSONEncoder().encode(invalid)))
        }

        let duplicateWithClock = snapshot {
            $0.applicationShortcut = HotkeyPreset.commandSpace.rawValue
            $0.clipboardShortcut = HotkeyPreset.optionSpace.rawValue
            $0.scratchpadShortcut = HotkeyPreset.commandOptionPeriod.rawValue
            $0.worldClockShortcut = HotkeyPreset.commandOptionPeriod.rawValue
        }
        XCTAssertFalse(duplicateWithClock.isValid)
        XCTAssertNil(duplicateWithClock.encode())
    }

    func testWorldClockHotkeyPresetsAndReservedShortcuts() {
        XCTAssertEqual(HotkeyMode.worldClock.defaultPreset, .commandOptionComma)
        XCTAssertEqual(HotkeyMode.worldClock.fallbackPreset, .commandF4)
        XCTAssertEqual(HotkeyMode.worldClock.displayName, "World Clock")

        XCTAssertEqual(HotkeyPreset.commandOptionComma.keyChord, KeyChord(key: KeyNames.comma, modifiers: [.command, .option]))
        XCTAssertEqual(HotkeyPreset.controlOptionComma.keyChord, KeyChord(key: KeyNames.comma, modifiers: [.control, .option]))
        XCTAssertEqual(HotkeyPreset.commandF4.keyChord, KeyChord(key: KeyNames.f4, modifiers: .command))
        XCTAssertEqual(HotkeyPreset.controlOptionF4.keyChord, KeyChord(key: KeyNames.f4, modifiers: [.control, .option]))
        XCTAssertEqual(HotkeyPreset.commandOptionComma.keyChord.displayName, "Opt+Cmd+,")
        XCTAssertEqual(HotkeyPreset.commandF4.keyChord.displayName, "Cmd+F4")

        XCTAssertEqual(KeyNames.all.filter { $0 == KeyNames.comma }, [KeyNames.comma])
        XCTAssertEqual(KeyNames.all.filter { $0 == KeyNames.f4 }, [KeyNames.f4])

        let expectedReserved = ReservedShortcut(
            chord: KeyChord(key: KeyNames.comma, modifiers: [.command, .option]),
            owner: HotkeyMode.worldClock.displayName
        )
        XCTAssertTrue(ReservedShortcut.defaults.contains(expectedReserved))

        let manager = HotkeyManager(preferences: preferences, callback: { _ in })
        XCTAssertTrue(manager.reservedShortcuts().contains(expectedReserved))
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
        XCTAssertEqual(preferences.string(forKey: Fixture.clockShortcutKey), saved.worldClockShortcut)
        XCTAssertEqual(preferences.data(forKey: ScratchpadFrame.preferenceKey).flatMap(ScratchpadFrame.decode), Fixture.validFrame)
        XCTAssertEqual(preferences.object(forKey: ClipboardManager.capturePausedKey) as? Bool, true)
        XCTAssertEqual(preferences.object(forKey: UninstallSettings.preferenceKey) as? Bool, true)
        XCTAssertEqual(preferences.object(forKey: WindowManagerController.preferenceKey) as? Bool, true)
        XCTAssertEqual(preferences.object(forKey: GestureCoordinator.guidanceShownKey) as? Bool, true)
        XCTAssertEqual(preferences.object(forKey: UpdateController.enabledPreferenceKey) as? Bool, false)
        XCTAssertEqual(preferences.object(forKey: AppUsageStore.trackingPausedKey) as? Bool, true)
        XCTAssertEqual(preferences.stringArray(forKey: WorldClockDefaultsKey.cities), Fixture.validWorldClockCities)
        XCTAssertEqual(preferences.string(forKey: WorldClockDefaultsKey.homeCity), Fixture.validHomeCity)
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

    func testFourShortcutDistinctnessAndWorldClockDefaultsValidation() throws {
        try writePrivateSnapshot(snapshot {
            $0.applicationShortcut = HotkeyPreset.commandSpace.rawValue
            $0.clipboardShortcut = HotkeyPreset.optionSpace.rawValue
            $0.scratchpadShortcut = HotkeyPreset.commandOptionPeriod.rawValue
            $0.worldClockShortcut = HotkeyPreset.commandOptionComma.rawValue
        })

        // Slot 2 claims commandF4 first, so a duplicate commandF4 in slot 3 drops cleanly.
        preferences.set(HotkeyPreset.commandF4.rawValue, forKey: Fixture.padShortcutKey)
        preferences.set(HotkeyPreset.commandF4.rawValue, forKey: Fixture.clockShortcutKey)
        makeStore().bootstrap()

        let deduplicated = try XCTUnwrap(readDiskSnapshot())
        XCTAssertTrue(deduplicated.isValid)
        XCTAssertEqual(deduplicated.scratchpadShortcut, HotkeyPreset.commandF4.rawValue)
        XCTAssertNil(deduplicated.worldClockShortcut)

        // Invalid disk and defaults World Clock arrays/slugs must fail closed to nil in reconciler.
        preferences.removePersistentDomain(forName: suiteName)
        preferences.set(Fixture.overLimitWorldClockCities, forKey: WorldClockDefaultsKey.cities)
        preferences.set("Invalid City", forKey: WorldClockDefaultsKey.homeCity)
        let invalidBase = snapshot {
            $0.worldClockCities = Fixture.duplicateWorldClockCities
            $0.worldClockHomeCity = "-bad"
        }
        let reconciled = AppSettingsReconciler(preferences: preferences).reconcile(base: invalidBase, replayFromDisk: true)
        XCTAssertNil(reconciled.snapshot.worldClockCities)
        XCTAssertNil(reconciled.snapshot.worldClockHomeCity)
        XCTAssertTrue(reconciled.snapshot.isValid)

        // Non-string arrays in defaults also fail closed to nil via stringArray(forKey:).
        preferences.set([1, 2, 3], forKey: WorldClockDefaultsKey.cities)
        let nonStringReconciled = AppSettingsReconciler(preferences: preferences).reconcile(base: .empty, replayFromDisk: false)
        XCTAssertNil(nonStringReconciled.snapshot.worldClockCities)

        // Argument-domain override on worldClockShortcut defers replay and protects disk shortcut against collision.
        preferences.setVolatileDomain(
            [Fixture.clockShortcutKey: HotkeyPreset.controlOptionF4.rawValue],
            forName: UserDefaults.argumentDomain
        )
        preferences.set(HotkeyPreset.commandOptionComma.rawValue, forKey: Fixture.padShortcutKey)
        let baseWithClock = snapshot {
            $0.scratchpadShortcut = HotkeyPreset.commandOptionPeriod.rawValue
            $0.worldClockShortcut = HotkeyPreset.commandOptionComma.rawValue
        }
        let argReconciled = AppSettingsReconciler(preferences: preferences).reconcile(base: baseWithClock, replayFromDisk: true)
        XCTAssertTrue(argReconciled.deferredReplay)
        XCTAssertEqual(argReconciled.snapshot.worldClockShortcut, HotkeyPreset.commandOptionComma.rawValue)
        XCTAssertEqual(argReconciled.snapshot.scratchpadShortcut, HotkeyPreset.commandOptionPeriod.rawValue)
        preferences.setVolatileDomain(savedArgumentDomain, forName: UserDefaults.argumentDomain)
    }

    func testWorldClockCitiesAndHomeCityRoundTripAndDeletion() throws {
        do {
            let store = makeStore()
            store.bootstrap()

            preferences.set(Fixture.validWorldClockCities, forKey: WorldClockDefaultsKey.cities)
            preferences.set(Fixture.validHomeCity, forKey: WorldClockDefaultsKey.homeCity)
            preferences.set(HotkeyPreset.controlOptionF4.rawValue, forKey: Fixture.clockShortcutKey)
            store.syncFromDefaultsAndSave()

            let saved = try XCTUnwrap(readDiskSnapshot())
            XCTAssertEqual(saved.worldClockCities, Fixture.validWorldClockCities)
            XCTAssertEqual(saved.worldClockHomeCity, Fixture.validHomeCity)
            XCTAssertEqual(saved.worldClockShortcut, HotkeyPreset.controlOptionF4.rawValue)

            // Updating homeCity persists the new valid slug cleanly.
            preferences.set(Fixture.updatedHomeCity, forKey: WorldClockDefaultsKey.homeCity)
            store.syncFromDefaultsAndSave()
            let changedHome = try XCTUnwrap(readDiskSnapshot())
            XCTAssertEqual(changedHome.worldClockHomeCity, Fixture.updatedHomeCity)
        }

        // Full domain reset between launches (prior store torn down) replays World Clock values from disk.
        preferences.removePersistentDomain(forName: suiteName)
        makeStore().bootstrap()
        XCTAssertEqual(preferences.stringArray(forKey: WorldClockDefaultsKey.cities), Fixture.validWorldClockCities)
        XCTAssertEqual(preferences.string(forKey: WorldClockDefaultsKey.homeCity), Fixture.updatedHomeCity)
        XCTAssertEqual(preferences.string(forKey: Fixture.clockShortcutKey), HotkeyPreset.controlOptionF4.rawValue)

        // Single-key deletion with syncedMarkerKey present deletes homeCity without replaying disk.
        preferences.removeObject(forKey: WorldClockDefaultsKey.homeCity)
        preferences.set(Fixture.updatedWorldClockCities, forKey: WorldClockDefaultsKey.cities)
        makeStore().bootstrap()
        XCTAssertNil(preferences.object(forKey: WorldClockDefaultsKey.homeCity))
        let updated = try XCTUnwrap(readDiskSnapshot())
        XCTAssertNil(updated.worldClockHomeCity)
        XCTAssertEqual(updated.worldClockCities, Fixture.updatedWorldClockCities)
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
        snapshot.worldClockShortcut = HotkeyPreset.commandOptionComma.rawValue
        snapshot.scratchpadFrame = Fixture.validFrame
        snapshot.clipboardCapturePaused = true
        snapshot.uninstallEnabled = true
        snapshot.windowManagerTiling = true
        snapshot.gestureGuidanceShown = true
        snapshot.updateCheckEnabled = false
        snapshot.rankingTrackingPaused = true
        snapshot.worldClockCities = Fixture.validWorldClockCities
        snapshot.worldClockHomeCity = Fixture.validHomeCity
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
