# Architecture

SweetMX is a Swift 6.2 macOS 26+ menu bar utility combining an application
launcher, clipboard history, Quick Scratchpad, World Clock, app uninstaller,
and optional tiling window manager.

## Targets and Isolation Boundaries

See [AGENTS.md](../AGENTS.md#targets) and [Package.swift](../Package.swift) for
the full target table (`SweetMX`, `WMCore`, `WMPlatform`, `WMControl`, `wm-sim`,
`wmctl`, `wm-windows`, `SweetMXTests`, and `SweetMXBenchmarks`) and dependencies.

Three boundaries govern builds and runtime isolation:

- **Main-actor isolation:** `SweetMX` opts into `.defaultIsolation(MainActor.self)`
  for UI responsiveness. `WMCore` uses Foundation only so `wm-sim` tests model
  rules without AppKit or permissions, and `WMPlatform` stays nonisolated so
  Accessibility queries never block typing or launcher rendering.
- **Test and benchmark separation:** `SweetMXTests` links `SweetMX`,
  `WMPlatform`, and `SnapshotTesting`; `SweetMXBenchmarks` links `SweetMX`,
  `WMCore`, `WMPlatform`, and `wm-windows` so Release-mode performance gates can
  launch real test windows.
- **Release binary stripping:** `scripts/bundle-app.sh` rejects any executable
  inside `SweetMX.app` beside `SweetMX`, and `scripts/check-release-binary.sh`
  (`make release-check`) proves `#if DEBUG` control-socket and Scratchpad dogfood
  symbols, strings, and `ScreenCaptureKit` links are absent from Release.

## Process Lifecycle and Exit Flushing

`Sources/SweetMX/main.swift` sets the `.accessory` activation policy
(`LSUIElement = true`). In `#if DEBUG` builds, `SWEETMX_SCRATCHPAD_DOGFOOD_DIR`
routes to the isolated dogfood runner instead of `AppDelegate`.

### Startup Order

1. **Relaunch handoff:** Wait on `--relaunch-after <pid>` so an exiting copy
   releases global hotkeys and files before the new instance initializes.
2. **Settings and signals:** Reconcile
   `AppSettingsStore`, and arm POSIX `SIGTERM`, `SIGINT`, and `SIGHUP` exit
   handlers.
3. **Launcher, indexing, and clipboard:** Construct `LauncherController` and
   `LauncherModel` first, then start FSEvents app monitoring, async indexing,
   and clipboard loading in parallel.
4. **Hotkeys, login item, and menu:** Bind global shortcuts with WM conflict
   checks, reconcile `LoginItemMenu` (`SMAppService.mainApp`), and install the
   status bar menu. `ScratchpadController`, `WorldClockController`, and
   `AppRankingWindowController` initialize lazily on first open.
5. **Window manager:** Attach `#if DEBUG` control-socket hooks and start
   `WindowManagerController` if tiling is enabled.
6. **Update checks:** Start `UpdateController` last (after `AppSettingsStore`
   replays settings) with a 15 s launch settle delay; guarantees zero network
   requests when `UpdateCheck.enabled` is `false`.

### Exit Flush Order

On quit or `SIGTERM`/`SIGINT`/`SIGHUP`, SweetMX flushes state unconditionally
even when tiling is off:

1. Stop `WindowManagerController` and restore managed windows to connected
   displays.
2. Stop `UpdateController` and unregister global shortcuts via `HotkeyManager`.
3. Flush Quick Scratchpad edits and geometry before syncing `AppSettingsStore`
   from `UserDefaults`, then flush clipboard history, app-ranking picks, and
   recent app launches.

## Durable App Settings

Non-TOML preferences mirror between `UserDefaults` (`com.sagmans.sweetmx`) and
`~/Library/Application Support/SweetMX/app-settings.json` via
`AppSettingsSnapshot` (schema v1, `64 KiB` limit), `AppSettingsReconciler`, and
`AppSettingsStore`:

- **Private atomic storage:** Reads and writes go through
  `WMPlatform.PrivateFileStore` (`0700` dir, `0600` file, `O_NOFOLLOW`,
  `st_nlink == 1`, `fsync`, atomic `renameat`).
- **Sync marker semantics:** `AppSettings.synced` in `UserDefaults` separates
  an explicit `defaults delete com.sagmans.sweetmx <Key>` (marker stays set, so
  deletion holds) from a cleared domain or fresh Mac (marker absent, so
  `app-settings.json` replays into `UserDefaults`). Command-line overrides defer
  setting the marker until a normal launch.
- **Fail-closed persistence FSM:** Tracks active writes, preserves corrupt
  JSON until a user setting changes, and locks out disk writes when path
  safety checks fail.
- **Relocation-safe login replay:** Stores a lowercase SHA-256 hex digest of
  the standardized `.app` bundle path (never plain paths or usernames) so
  relocation between `/Applications` and `~/Applications` replays Launch at
  Login intent cleanly.

## Domain Modules and Dependency DAGs

Each target enforces an acyclic intra-target file DAG with leaf values, tokens,
and protocols below coordinators and views:

| Domain Directory | Responsibility & Layering Invariant |
| --- | --- |
| `Sources/SweetMX/Protocols/` & `System/` | Protocol seams above AppKit/Foundation globals; `FileSystemProtocol` owns local/standardized URL and ancestor symlink checks, while `BundleMetadata.swift` shares layout constants and bounded `Info.plist` decoding |
| `Sources/SweetMX/Settings/` | Pure `AppSettingsSnapshot` and `AppSettingsReconciler` below `AppSettingsStore` (`PrivateFileStore`) |
| `Sources/SweetMX/Updates/` | Strict `ReleaseVersion` and zero-body `HEAD` `UpdateFetcher.swift` below `InstallSource` (reusing `HomebrewReceipt.findCaskToken`), `UpdateController`, and `UpdateMenu` |
| `Sources/SweetMX/Search/` | Pure `FuzzyMatcher` (`MatchTier`) and scan roots below FSEvents monitoring, breadth-first `ApplicationIndexer` (including Cryptex system apps), locked `SearchService`, `CoalescedPrivateFileWriter` shared by `RecentApplicationsStore` and `AppUsageStore`, and `AppUsageSnapshot` (`PrivateFileStore`, [SEARCH-RANKING.md](SEARCH-RANKING.md)) |
| `Sources/SweetMX/Clipboard/` | Retention limits and external SHA-256 image storage below `ClipboardHistoryStore`, `@MainActor ClipboardManager`, and replay ([CLIPBOARD.md](CLIPBOARD.md)) |
| `Sources/SweetMX/Scratchpad/` | Pure UTF-16 `Markdown*` parsers below TextKit 1 viewport styling, `.string`-only pasteboard isolation, `ScratchpadStore`, and `#if DEBUG` `Dogfood/` ([SCRATCHPAD.md](SCRATCHPAD.md)) |
| `Sources/SweetMX/WorldClock/` | `nonisolated` `WorldClockProjection`, `WorldClockMapData` / `WorldClockMapPayload` (Natural Earth `110m`), `WorldClockCityCatalog` / `WorldClockCatalogData` (`319` cities), `SolarTerminator`, and `WorldClockPinLayout` below `@MainActor` `WorldClockModel`, `WorldClockPanel`, `WorldClockController`, `WorldClockMapView` (`WorldClockCityPinView`, `WorldClockMapOverlays`, `MapHoverTrackingOverlay`), and `WorldClockView` / `WorldClockChromeViews` ([WORLD-CLOCK.md](WORLD-CLOCK.md)) |
| `Sources/SweetMX/{Models,Shell,UI}/` | Shared `FloatingPanel` (`UI/FloatingPanel.swift`), Liquid Glass chrome (`UI/GlassSurface.swift`), observable mode models, and per-row selection flags below `LauncherController` (`LauncherPanel`) and SwiftUI views |
| `Sources/SweetMX/Uninstall/` | Closure-decoupled (`UninstallDependencies`) target/receipt/library inspection and Trash-only executor; never imports `Models/` ([UNINSTALL.md](UNINSTALL.md)) |
| `Sources/SweetMX/WindowManager/`, `Sources/WMCore/`, `Sources/WMPlatform/` | AppKit bridge over pure `WMCore` state, layout, replay, and TOML rules, plus off-main `WMPlatform` Accessibility, displays, Carbon hotkeys, `Touch.swift`, and rescue ([WINDOW-MANAGER.md](WINDOW-MANAGER.md)) |

## Data Locations and Defaults Map

All durable user files live under `~/Library/Application Support/SweetMX/`
(`AppDataLocation.swift`):

| Path | Format & Limits | Permissions / Store | Owner |
| --- | --- | --- | --- |
| `app-settings.json` | JSON v1 (`<= 64 KiB`) | `0700`/`0600` (`PrivateFileStore`) | `AppSettingsStore` |
| `app_usage.json` | JSON v1 (`<= 128 KiB`, `<= 500` entries, `5 s` pick coalesce) | `0700`/`0600` (`PrivateFileStore`) | `AppUsageStore` |
| `clipboard_history.json` | JSON (`<= 64 MiB` read) | `0700`/`0600` (`writePrivateFile`) | `ClipboardHistoryStore` |
| `clipboard_images/<UUID>` | Raw image bytes (`<= 8 MiB` each), SHA-256 verified | `0700` dir, `0600` files | `ClipboardImageStore` |
| `scratchpad.md` | UTF-8 Markdown (`<= 512 KiB`) | `0700`/`0600` (`PrivateFileStore`) | `ScratchpadStore` |
| `recent_applications.json` | JSON (`<= 64 KiB`, `<= 50` entries, `5 s` debounce) | `0700`/`0600` (`PrivateFileStore`) | `RecentApplicationsStore` |
| `applications_cache.json` | JSON v3 (BFS depth `0...3`, `4096` entries/root cap) | Atomic file write (non-PII app index) | `ApplicationIndexer` |
| `window-manager.toml` | User TOML config (`<= 256 KiB`) | Follows valid symlinks; `lstat` rejects broken symlinks (`ConfigFile`) | `WMConfigController` |
| `wm-session.json` | JSON layout & slots (`<= 256 KiB`) | `0700`/`0600` (`PrivateFileStore`) | `SessionStore` |
| `wm-rescue.json` | JSON pre-tiling frames (`<= 256 KiB`) | `0700`/`0600` (`PrivateFileStore`) | `CrashRescueStore` |

`UserDefaults` (`com.sagmans.sweetmx`) keys and persistence behavior:

| Key | Type | Mirrored in `app-settings.json` | Purpose |
| --- | --- | --- | --- |
| `AppSettings.synced` | `Bool` | No (defaults-domain marker) | Tracks whether `app-settings.json` synced with defaults |
| `GlobalShortcut.application` | `String` preset | Yes | App Search global shortcut preset |
| `GlobalShortcut.clipboard` | `String` preset | Yes | Clipboard History global shortcut preset |
| `GlobalShortcut.scratchpad` | `String` preset | Yes | Quick Scratchpad global shortcut preset |
| `GlobalShortcut.worldClock` | `String` preset | Yes | World Clock global shortcut preset |
| `Scratchpad.frame` | `Data` JSON | Yes | Normalized `(relX, relY, width, height)` geometry |
| `WorldClock.cities` | `[String]` slugs | Yes | Ordered pinned city IDs (`<= 10`, validated against `WorldClockCatalog`) |
| `WorldClock.homeCity` | `String` slug | Yes | Preferred Home city ID for the active system timezone (preserved across travel) |
| `AppRanking.trackingPaused` | `Bool` | Yes | Pauses search pick-frequency recording across launches |
| `ClipboardCapturePaused` | `Bool` | Yes | Persists clipboard capture pause across launches |
| `Uninstall.enabled` | `Bool` | Yes | Enables `Cmd+U` / **Uninstall…** in app search |
| `WindowManager.tiling` | `Bool` | Yes | Enables tiling window manager on launch |
| `WindowManager.gestureGuidanceShown` | `Bool` | Yes | One-time trackpad conflict banner flag |
| `UpdateCheck.enabled` | `Bool` | Yes | Enables automatic at-most-daily release checks (defaults to `true`) |
| `UpdateCheck.lastCheckedAt` | `Double` | No (local cadence) | Epoch timestamp enforcing at-most-daily automatic checks |
| `UpdateCheck.lastKnownVersion` | `String` | No (local cache) | Cached canonical version shown on launch while auto-checks are enabled |

For trust boundaries, threat controls, and storage hardening details across all
subsystems, see [SECURITY.md](../SECURITY.md).
