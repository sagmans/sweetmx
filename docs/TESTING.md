# SweetMX Testing Guide

This guide covers SweetMX's test layout, how to run suites and coverage,
uninstall safety tests, snapshot testing, and the local Git hook gates.

Companion guides:

- [WM-TESTING.md](WM-TESTING.md) — window manager scenarios, 100k fuzzing,
  control socket, live window checks, and Quick Scratchpad dogfooding pointer
- [TESTING-AUTHORING.md](TESTING-AUTHORING.md) — dependency injection,
  `MockFileSystem`, shared fixtures, writing tests/mocks, and snapshot workflow
- [SCRATCHPAD-DOGFOOD.md](SCRATCHPAD-DOGFOOD.md) — 40-scenario Quick Scratchpad
  real-app metrics and `@2x` Retina visual rubric
- [PERFORMANCE.md](PERFORMANCE.md) — release benchmark gate and profiling

## Table of Contents

- [Overview](#overview)
- [Directory Structure](#directory-structure)
- [Running Tests](#running-tests)
- [Test Categories](#test-categories)
- [Uninstall Tests](#uninstall-tests)
- [Local Checks (Git Hooks)](#local-checks-git-hooks)
- [Code Coverage](#code-coverage)
- [Troubleshooting](#troubleshooting)

---

## Overview

SweetMX combines XCTest suites, deterministic window manager scenario and fuzz
oracles, live desktop checks, and real-app Quick Scratchpad dogfooding:

- **Unit Tests** — isolate components behind `Protocols/` seams and `Mocks/`
- **Integration Tests** — verify search and clipboard pipelines end to end
- **UI & Key-Routing Tests** — verify launcher models, panels, and shortcuts
- **Snapshot & Accessibility Tests** — catch visual and VoiceOver regressions
- **Window Manager & Scratchpad Suites** — see [WM-TESTING.md](WM-TESTING.md)

---

## Directory Structure

```text
SweetMX/
├── Sources/SweetMX/
│   ├── main.swift           # Executable entry point
│   ├── App/                 # AppDelegate, AppStatusMenuController, AppTelemetry, hotkeys, relaunch/login
│   ├── Clipboard/           # ClipboardLimits, ClipboardItem, ClipboardHistoryStore, ClipboardManager, replay
│   ├── Search/              # FuzzyMatcher, ApplicationIndexer, SearchService, scan roots, recents
│   ├── Settings/            # AppSettingsSnapshot, AppSettingsReconciler, AppSettingsStore, migration
│   ├── Scratchpad/          # Markdown engine, ScratchpadTokens, TextView (+Pasteboard), styling/drawing, Dogfood/
│   ├── WindowManager/       # WindowManagerController, WMConfigController, WMSystemEventBridge, menu, gestures, #if DEBUG socket
│   ├── Models/              # LauncherTypes, LauncherSearchCoordinator, LauncherModel, sub-models
│   ├── Shell/               # LauncherController and LauncherPanel key routing
│   ├── Uninstall/           # UninstallTypes, UninstallInspection, scanner, notices, executor, seams
│   ├── UI/                  # SwiftUI views, UninstallSheet/ConfirmationRows, PasteToast, design tokens, caches
│   ├── Protocols/           # Dependency abstraction protocols (6 files)
│   └── System/              # Production macOS adapters (6 files)
│
├── Sources/WMCore/          # Acyclic Foundation-only WM model, TOML parser, rules, session replay
├── Sources/WMPlatform/      # Off-main-actor AX engine, TilingRun collaborators, Touch/TouchMonitor, rescue
├── Sources/WMControl/       # Control socket wire format (#if DEBUG)
├── Sources/wm-sim/          # Dev tool: runs WMCore scenarios and fuzzers without real windows
├── Sources/wmctl/           # Dev tool: control client for a development build
├── Sources/wm-windows/      # Dev tool: opens helper windows for live checks and benchmarks
│
├── Tests/WMScenarios/       # WM scenario inputs, golden .expected outputs, config/, gestures/, invalid/
├── Tests/SweetMXBenchmarks/ # PerformanceGateTests, LauncherBenchmarks, WindowManagerBenchmarks, fixtures
├── Tests/SweetMXTests/
│   ├── Fixtures/            # AppDirectoryFixture, ClipboardTestFixture, SnapshotTestHarness, UninstallSheetFixture, UninstallTestFixtures
│   ├── Mocks/               # Thread-safe Mutex<State> MockFileSystem and system doubles
│   ├── __Snapshots__/       # Golden light/dark PNGs for SnapshotTests & UninstallSheetSnapshotTests
│   └── *Tests.swift         # Unit, integration, Markdown, FocusTracker, UI, snapshot, a11y, and uninstall suites
│
├── .githooks/               # Tracked pre-commit, commit-msg, and pre-push gates
└── scripts/
    ├── setup-hooks          # Sets core.hooksPath=.githooks for this clone
    ├── wm-scenarios.sh      # Window manager scenario & fuzz suite (run by make test)
    ├── wm-live/             # Live desktop checks (run, lib, lib-assertions, lib-apps, checks-*)
    ├── scratchpad-dogfood.sh # Isolated #if DEBUG Quick Scratchpad suite
    └── coverage-report.sh   # Local LLVM coverage report and --badge JSON generator (jq)
```

---

## Running Tests

```bash
# Full Swift suite plus window manager scenarios and fuzzing
make test

# Swift XCTest suite only (faster iteration)
swift build && swift test

# Run a specific test class or method
swift test --filter SearchServiceTests
swift test --filter SearchServiceTests.testExactMatchScoresHighest

# Run window manager scenarios and fuzzers only
make wm-scenarios

# Run tests with code coverage enabled
swift test --enable-code-coverage
```

---

## Test Categories

### Unit & Characterization Tests

| Test File | Component | What It Tests |
| --- | --- | --- |
| `SearchServiceTests.swift` | `SearchService` | Fuzzy scoring, ranking, and tie-breaking |
| `FuzzyMatcherTests.swift` | `FuzzyMatcher` | Folding, scoring, and matched highlight runs |
| `ApplicationIndexerTests.swift` | `ApplicationIndexer` | Directory scanning, `.app` detection, recents, deduplication |
| `ClipboardManagerTests.swift` | `ClipboardManager` | Capture pace, deduplication, limits, privacy filters |
| `ClipboardManagerPersistenceAndSearchTests.swift` | `ClipboardHistoryStore` | Atomic persistence, image payloads, archive migration, search |
| `LegacyDataMigrationTests.swift` | `LegacyDataMigration` | One-time migration from Bitekey and AppleBox |
| `AppSettingsStoreTests.swift` | `AppSettingsStore`, `AppSettingsReconciler` | Schema validation, defaults sync, launch-arg overrides, corrupt/unsafe file FSM |
| `MarkdownSyntaxEditingTests.swift` | `MarkdownSyntax`, `MarkdownEditing`, `MarkdownTaskTree` | CommonMark fences, inline links, checkbox edits, subtree clear |
| `FocusTrackerTests.swift` | `FocusTracker`, `CloseFallbackLedger` | Grace deadlines, activation bounce suppression, close recovery |
| `TouchGestureTests.swift` | `Touch`, `TouchMonitor`, `SystemGestureConflict` | Fail-closed loader fallback, latch rules, conflict detection |

### Integration, UI, Snapshot & Accessibility Tests

| Test File | What It Tests |
| --- | --- |
| `SearchFlowIntegrationTests.swift` | End-to-end indexing and query flow across `AppDirectoryFixture` |
| `ClipboardFlowIntegrationTests.swift` | Deterministic clipboard capture, search, and replay via `ClipboardTestFixture` |
| `LauncherModelTests.swift` | Modes, selection, presentation, Escape handling, highlight state |
| `LauncherPanelKeyRoutingTests.swift` | Panel key routing, copy shortcuts, and `⌘U` uninstall key rules |
| `SnapshotTests.swift` | Light/dark visual references for launcher modes, selection, and preview |
| `AccessibilityTests.swift` | VoiceOver labels, hints, hosted AppKit controls, keyboard navigation |

For window manager scenarios, fuzzing, control socket, live desktop checks, and
Quick Scratchpad dogfooding, see [WM-TESTING.md](WM-TESTING.md).

### Paste Permission (Manual Check)

Automatic paste requires macOS paste permission, which automated suites mock
via `MockEventSource`. To verify the live flow, run a dev build without the
grant: at launch macOS prompts once, the menu bar icon shows an orange dot, and
**Relaunch to Enable Paste** highlights in orange. Pressing Return on a clip
copies it without a second prompt and displays the Settings guidance toast.
After granting permission in **System Settings → Privacy & Security → Device
Control & Data Access** (macOS 27) or **Accessibility** (macOS 26), choose
**Relaunch to Enable Paste** to confirm history stays intact and Return pastes.

To prove the grant survives rebuilds, run `make local-signing` once, grant the
permission, run `make install` again, and paste a clip with no new prompt.

---

### Uninstall Tests

The uninstall flow (see [UNINSTALL.md](UNINSTALL.md)) removes files from disk,
so every automated test follows one rule:

> **Rule:** An uninstall test never touches a real app, the real Trash, the
> real Finder, or the real home folder. Tests use mocks (with `/Users/testuser`
> as the mock home) or temporary directories created and deleted by the test.

#### Seams and Mocks

| Seam | Mock | What Tests Script |
| --- | --- | --- |
| `FileSystemProtocol` | `MockFileSystem` | `trashItemResults`, writable folders, links, resolved paths, resource IDs, sizes, race hooks (`onTrashItem`, `onCopyItem`) |
| `WorkspaceProtocol` | `MockWorkspace` | Running apps per bundle path, bundle-ID lookups, reveal and open spies |
| `RunningApplicationHandle` | `MockRunningApplication` | `isTerminated`, `terminate()`, and `terminatesAfterReads` without wall-clock waits |
| `CodeIdentityProtocol` | `MockCodeIdentity` | Signed identifier per bundle (unscripted bundles read as unsigned) |
| `FinderTrashProtocol` | `MockFinderTrash` | Per-item or default Trash outcomes and timeout recording |

`WorkspaceProtocol` omits force-quit by design. `UninstallPolicy.finderHandOffEnabled`
defaults to `true` and is injected into `UninstallExecutor` so tests verify both
direct Trash and Finder hand-off paths plus pre-Finder symlink/identity checks.

#### Uninstall Test Files

| Test File | What It Proves |
| --- | --- |
| `UninstallTargetResolverTests.swift` | Accepted vs refused bundles (symlinks, `/System/`, required Apple apps, SweetMX, bad plists), code identity |
| `RelatedItemScannerMatchingTests.swift` | Bundle-ID, name-matched, and symlink-filtered `~/Library` discovery |
| `RelatedItemScannerLockingTests.swift` | Lock reasons and precedence (identity, duplicate copy, sandbox, incomplete index, ambiguous name) |
| `RelatedItemScannerHomebrewTests.swift` | Homebrew Caskroom receipt matching and `zap` path sanitization |
| `UninstallNoticeTests.swift` | Homebrew command, vendor notices, system-extension blocks, fail-closed listing errors |
| `UninstallExecutorTests.swift` | Quit wait, re-resolution, move order, partial failure isolation, zero `removeItem` calls |
| `UninstallExecutorFinderTests.swift` | Finder hand-off outcomes and TOCTOU symlink/target races right before hand-off |
| `UninstallExecutorRealFileSystemTests.swift` | Real temporary-folder symlink gates using a recording Trash stub and `MockFinderTrash` |
| `SystemUninstallSeamsTests.swift` | Real system adapters (links, permissions, sizes, signatures) on a temp folder without trashing |
| `UninstallSheetModelTests.swift` | Two-way choice, `⌘A`, locked rows, button labels, selection filtering |
| `UninstallSheetExecutionTests.swift` | Confirmation guards, app-index refresh, moving/leaving states, result hand-off |
| `Fixtures/UninstallSheetFixture.swift` | Shared scripted Mac fixture used by sheet model and snapshot suites |
| `UninstallSheetSnapshotTests.swift` | Light/dark visual references for 7 sheet/result states via `SnapshotTestHarness` |
| `LauncherPanelKeyRoutingTests.swift` | `⌘U` key routing in app search only, repeat ignore, clipboard pass-through |

#### Uninstall Sheet Snapshots

References live under
`Tests/SweetMXTests/__Snapshots__/UninstallSheetSnapshotTests/`. Re-record on
macOS 26+ only after deliberate UI changes:

```bash
RECORD_SNAPSHOTS=1 swift test --filter UninstallSheetSnapshotTests
swift test --filter UninstallSheetSnapshotTests
```

Inspect every modified PNG for intended visuals and zero personal data before
committing. See [TESTING-AUTHORING.md](TESTING-AUTHORING.md#snapshot-testing)
for the shared `SnapshotTestHarness` rules.

---

## Local Checks (Git Hooks)

SweetMX has no hosted push or pull-request CI. Every gate runs locally via
tracked hooks in `.githooks/`. Enable them once per clone:

```bash
make hooks   # same as ./scripts/setup-hooks
```

| Hook | Checks |
| --- | --- |
| `pre-commit` | Staged secret scan (`gitleaks`), Markdown lint (`markdownlint-cli2`), `make format-check`, `make lint`, staged script lint (`shellcheck`, `shfmt`, `ruff`) |
| `commit-msg` | Conventional subject, WHY body, DCO `Signed-off-by` (`.githooks/GIT_CONVENTION.md`) |
| `pre-push` (per commit) | Commit signature, DCO sign-off, message rules, `gitleaks` |
| `pre-push` (per tip) | `make format-check lint lint-scripts cask-check audit-swift-dependencies swift-sast duplication`, `swift build`, `make test release-check benchmark` |

- `make swift-sast` runs `.semgrep-swift.yml` across `Sources/`, `Resources/`,
  and Swift scripts, ignoring inline `nosemgrep` comments and failing when
  skipped Swift spans exceed `MAX_SKIPPED_LINES` in `scripts/swift-sast.sh`.
- `make duplication` fails on duplicated blocks in production Swift.
- `make release-check` proves zero `#if DEBUG` control-socket or Scratchpad
  dogfood symbols compile into the Release executable.
- Never bypass hooks with `--no-verify`; all checks require macOS and fail
  closed on other hosts.

---

## Code Coverage

Use `scripts/coverage-report.sh` for local reports and shields.io badge JSON
(computed directly from LLVM coverage JSON with `jq`, no Python runtime):

```bash
# Per-file coverage report
./scripts/coverage-report.sh

# Summary line only
./scripts/coverage-report.sh --summary

# Interactive HTML report (opens in browser)
./scripts/coverage-report.sh --html

# Raw LLVM coverage JSON on stdout
./scripts/coverage-report.sh --json

# Shields.io badge JSON on stdout + atomic write to coverage-badge.json
./scripts/coverage-report.sh --badge
```

Aim for **80%+** coverage on core logic (`SearchService`, `ApplicationIndexer`,
`ClipboardManager`, `MarkdownSyntax`) and **60%+** overall source coverage,
prioritizing critical paths and edge cases over raw percentage targets.

---

## Troubleshooting

- **"No such module 'SweetMX'":** run `swift build && swift test` first.
- **Snapshot missing reference:** record with `RECORD_SNAPSHOTS=1` (see
  [TESTING-AUTHORING.md](TESTING-AUTHORING.md#snapshot-testing)), inspect the
  PNG, and re-run without the flag.
- **Hooks not running:** run `./scripts/setup-hooks` and verify
  `git config --show-origin --get core.hooksPath` prints `.githooks`.
