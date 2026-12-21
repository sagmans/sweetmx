# SweetMX Testing Guide

Overview of SweetMX's test suites, running commands, uninstall safety suites,
local Git hook gates, and LLVM code coverage.

Companion guides:

- [ARCHITECTURE.md](ARCHITECTURE.md) — SwiftPM targets, actor isolation, and
  source layout
- [SEARCH-RANKING.md](SEARCH-RANKING.md) — 4-tier matching, 30-day decay
  frecency, pick isolation, and private ranking storage
- [WM-TESTING.md](WM-TESTING.md) — window manager scenarios, 100k fuzzing,
  control socket, and live desktop checks
- [TESTING-AUTHORING.md](TESTING-AUTHORING.md) — dependency seams,
  `Mutex<State>` mocks, fixtures, and snapshot workflow
- [SCRATCHPAD-DOGFOOD.md](SCRATCHPAD-DOGFOOD.md) — 40-scenario Quick Scratchpad
  real-app metrics and `@2x` Retina rubric
- [PERFORMANCE.md](PERFORMANCE.md) — release benchmark gate and profiling

## Overview

| Suite | Location | What It Verifies |
| --- | --- | --- |
| XCTest (`SweetMXTests`) | `Tests/SweetMXTests/` | Unit, integration, key routing, accessibility, light/dark snapshots, uninstall safety |
| WM scenarios & fuzzers | `Tests/WMScenarios/`, `scripts/wm-scenarios.sh` | Deterministic `wm-sim` state transitions, config/gesture/session fuzzers, `wmctl` CLI errors |
| Live WM checks | `scripts/wm-live/` | Real-window tiling, hotkeys, workspaces, focus, and rescue (`make wm-live`, see [WM-TESTING.md](WM-TESTING.md#live-window-checks)) |
| Scratchpad dogfooding | `Sources/SweetMX/Scratchpad/Dogfood/` | Isolated `#if DEBUG` Quick Scratchpad layout/metrics/captures (`make scratchpad-dogfood`, see [SCRATCHPAD-DOGFOOD.md](SCRATCHPAD-DOGFOOD.md)) |
| Performance gate | `Tests/SweetMXBenchmarks/` | Release-mode latency, heap, idle cost, and binary-size limits (`make benchmark`, see [PERFORMANCE.md](PERFORMANCE.md)) |

## Running Tests

```bash
make test                         # Python entry policy + XCTest + WM scenarios/fuzzers
swift build && swift test         # XCTest suite only (fast iteration)
swift test --filter SearchServiceTests
swift test --filter SearchServiceTests.testExactMatchScoresHighest
make wm-scenarios                 # WM scenarios and fuzzers only
make wm-live                      # Live desktop WM checks (unlocked screen + AX permission)
make scratchpad-dogfood           # Isolated Quick Scratchpad real-app suite
```

## Test Categories

### Unit, Integration & UI Suites (`Tests/SweetMXTests/`)

| Area | Coverage |
| --- | --- |
| Search & Indexing | `FuzzyMatcher`, `ApplicationIndexer` roots/recents/deduplication, baseline `SearchService` scoring (`SearchServiceTests.swift`), plus weighted `SearchService` probe in `SweetMXBenchmarks` |
| Clipboard | Capture pace, limits, privacy filters, `ClipboardHistoryStore` atomic persistence/images, search ranking, and restart flow |
| Settings & File Safety | `AppSettingsStore` / `AppSettingsSnapshot` v1 schema (including `AppRanking.trackingPaused` replay), defaults sync, corrupt/unsafe FSM (`AppSettingsStoreTests.swift`) |
| Quick Scratchpad | UTF-16 `MarkdownSyntax` fences, `http`/`https` link allowlist, checkbox edits, and subtree clear |
| Window Manager & Gestures | `FocusTracker` grace/bounce/close recovery, fail-closed `Touch` loader, gesture latch rules, and system conflict checks |
| Launcher UI, Snapshots & A11y | `LauncherModel` modes/selection (`LauncherTestHarness`), panel key routing (`Cmd+U`), light/dark `SnapshotTests`, and VoiceOver labels/controls (`AccessibilityTests`) |

### Paste Permission (Manual Check)

Automated suites mock paste injection via `MockEventSource`. To check live
pasting, run a debug build without permission: macOS prompts once at launch,
the menu bar icon shows an orange dot, and **Relaunch to Enable Paste**
highlights in orange; after granting permission (see
[CLIPBOARD.md](CLIPBOARD.md#replaying-and-pasting-clips)), **Relaunch to
Enable Paste** keeps history intact and enables pasting.

To verify permission persistence across rebuilds, run `make local-signing`
once, grant permission, run `make install` again, and paste with no new prompt.

## Uninstall Tests

The uninstall flow ([UNINSTALL.md](UNINSTALL.md)) removes items from disk, so
every test obeys one rule:

> **Rule:** An uninstall test never touches a real app, the real Trash, the
> real Finder, or the real home folder. Tests use mocks (`/Users/testuser`
> mock home) or temporary directories created and deleted by the test.

### Seams and Mocks

| Seam | Mock | What Tests Script |
| --- | --- | --- |
| `FileSystemProtocol` | `MockFileSystem` | `trashItemResults`, writable dirs, links, resolved paths, resource IDs, sizes, race hooks (`onTrashItem`) |
| `WorkspaceProtocol` | `MockWorkspace` | Running apps per bundle path, bundle-ID lookups, reveal and open spies |
| `RunningApplicationHandle` | `MockRunningApplication` | `isTerminated`, `terminate()`, `terminatesAfterReads` without wall-clock waits |
| `CodeIdentityProtocol` | `MockCodeIdentity` | Signed identifier per bundle (unscripted bundles read as unsigned) |
| `FinderTrashProtocol` | `MockFinderTrash` | Per-item/default Trash outcomes, timeout recording, `onMove` race hook |

`WorkspaceProtocol` omits force-quit by design. `UninstallPolicy.finderHandOffEnabled`
defaults to `true` and is injected into `UninstallExecutor` so tests cover both
direct Trash and Finder hand-off plus pre-Finder symlink/identity checks.

### Uninstall Suites (`Tests/SweetMXTests/`)

All sheet model and snapshot suites share `Fixtures/UninstallSheetFixture.swift`:

- **Target & notice validation:** `UninstallTargetResolverTests.swift` (accepted
  vs refused bundles, symlinks, `/System/`, required Apple apps, SweetMX,
  signing) and `UninstallNoticeTests.swift` (Homebrew, vendor, system-extension
  notices).
- **Related-item discovery & locking:** `RelatedItemScannerMatchingTests.swift`,
  `RelatedItemScannerLockingTests.swift`, and
  `RelatedItemScannerHomebrewTests.swift` (bundle-ID, name, Caskroom receipt,
  and lock precedence).
- **Execution & real filesystem seams:** `UninstallExecutorTests.swift`,
  `UninstallExecutorFinderTests.swift`, `UninstallExecutorRealFileSystemTests.swift`,
  and `SystemUninstallSeamsTests.swift` (quit waits, TOCTOU symlink gates,
  Finder hand-off, real temp-dir `itemKind`/link/size seams).
- **Sheet UI, snapshots & keys:** `UninstallSheetModelTests.swift` (`Cmd+A`,
  two-way choice, locked rows), `UninstallSheetExecutionTests.swift`,
  `UninstallSheetSnapshotTests.swift`, and `LauncherPanelKeyRoutingTests.swift`
  (`Cmd+U` routing).

### Uninstall Sheet Snapshots

References live under `Tests/SweetMXTests/__Snapshots__/UninstallSheetSnapshotTests/`.
Re-record on macOS 26+ only after deliberate UI changes, inspect every modified
PNG, and re-run without `RECORD_SNAPSHOTS`:

```bash
RECORD_SNAPSHOTS=1 swift test --filter UninstallSheetSnapshotTests
swift test --filter UninstallSheetSnapshotTests
```

See [TESTING-AUTHORING.md](TESTING-AUTHORING.md#snapshot-testing) for shared
`SnapshotTestHarness` conventions.

## Local Checks (Git Hooks)

SweetMX has no hosted CI; `.githooks/` runs every check locally (enable once
with `make hooks`, requires macOS, never skip with `--no-verify`). See
[AGENTS.md](../AGENTS.md#git-hooks--tool-pins) for the complete hook contract
and tool pins. Testing-focused push gates:

- `make swift-sast`: runs `.semgrep-swift.yml` across `Sources/`, `Resources/`,
  and Swift scripts, ignoring inline `nosemgrep` comments and failing when
  skipped spans exceed `MAX_SKIPPED_LINES` in `scripts/swift-sast.sh`.
- `make duplication`: fails on duplicated blocks in production Swift.
- `make release-check`: proves zero `#if DEBUG` control-socket or Scratchpad
  dogfood symbols, strings, or `ScreenCaptureKit` links ship in Release.

## Code Coverage

Use `./scripts/coverage-report.sh` for local LLVM reports and shields.io badge
JSON (computed directly via `jq` with no Python runtime):

```bash
./scripts/coverage-report.sh           # Per-file coverage table
./scripts/coverage-report.sh --summary # Summary line only
./scripts/coverage-report.sh --html    # Interactive HTML report in browser
./scripts/coverage-report.sh --json    # Raw LLVM coverage JSON on stdout
./scripts/coverage-report.sh --badge   # Shields.io JSON + atomic coverage-badge.json
```

Target **80%+** coverage on core logic (`SearchService`, `ApplicationIndexer`,
`ClipboardManager`, `MarkdownSyntax`) and **60%+** overall source coverage,
prioritizing critical paths and edge cases.

## Troubleshooting

- **"No such module 'SweetMX'":** run `swift build && swift test` first.
- **Snapshot missing reference:** record with `RECORD_SNAPSHOTS=1`
  ([TESTING-AUTHORING.md](TESTING-AUTHORING.md#snapshot-testing)), inspect the
  PNG, and re-run without the flag.
- **Hooks not running:** run `./scripts/setup-hooks` and verify
  `git config --show-origin --get core.hooksPath` prints `.githooks`.
