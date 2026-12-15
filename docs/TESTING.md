# SweetMX Testing Guide

This document provides a comprehensive guide to the testing architecture,
patterns, and practices used in the SweetMX project.

## Table of Contents

- [Overview](#overview)
- [Directory Structure](#directory-structure)
- [Running Tests](#running-tests)
- [Test Categories](#test-categories)
- [Dependency Injection](#dependency-injection)
- [Writing New Unit Tests](#writing-new-unit-tests)
- [Writing New Mocks](#writing-new-mocks)
- [Snapshot Testing](#snapshot-testing)
- [Local Checks (Git Hooks)](#local-checks-git-hooks)
- [Code Coverage](#code-coverage)

---

## Overview

SweetMX uses a comprehensive testing strategy that includes:

- **Unit Tests** - Testing individual components in isolation
- **Integration Tests** - Testing component interactions end-to-end
- **UI Tests** - Testing launcher state, panel key routing, and the views
- **Snapshot Tests** - Catching visual regressions
- **Accessibility Tests** - Ensuring the UI is accessible

All tests are built on top of XCTest and use dependency injection to enable
thorough testing without requiring actual system interactions.

---

## Directory Structure

```text
SweetMX/
├── Sources/SweetMX/
│   ├── Protocols/           # Dependency abstraction protocols
│   │   ├── FileSystemProtocol.swift
│   │   ├── PasteboardProtocol.swift
│   │   ├── WorkspaceProtocol.swift
│   │   ├── CodeIdentityProtocol.swift
│   │   ├── FinderTrashProtocol.swift
│   │   └── EventSourceProtocol.swift
│   ├── System/              # Production implementations
│   │   ├── SystemFileManager.swift
│   │   ├── SystemPasteboard.swift
│   │   ├── SystemWorkspace.swift
│   │   ├── SystemCodeIdentity.swift
│   │   ├── SystemFinderTrash.swift
│   │   └── SystemEventSource.swift
│   ├── Models/              # Observable launcher state (LauncherModel and sub-models)
│   ├── Shell/               # Panel, controller, and key routing
│   ├── Uninstall/           # Rules and checks to uninstall an app
│   ├── UI/                  # SwiftUI views, design tokens, and caches
│   └── ...                  # Core application files
│
├── Sources/WMCore/          # Window manager model (Foundation only)
├── Sources/WMPlatform/      # Real windows, keys and touches
├── Sources/WMControl/       # Control socket wire format (development builds only)
├── Sources/wm-sim/          # Development tool: runs the model, no window needed
├── Sources/wmctl/           # Development tool: control client for a development build
├── Sources/wm-windows/      # Development tool: opens test windows for the live checks
│
├── Tests/WMScenarios/       # Window manager scenario files and expected output
│   └── invalid/             # Files that wm-sim must refuse, and the error for each
│
├── Tests/SweetMXTests/
│   ├── Mocks/               # Mock implementations for testing
│   │   ├── MockFileSystem.swift
│   │   ├── MockPasteboard.swift
│   │   ├── MockWorkspace.swift
│   │   ├── MockCodeIdentity.swift
│   │   ├── MockFinderTrash.swift
│   │   └── MockEventSource.swift
│   ├── __Snapshots__/       # Snapshot reference images
│   │   ├── SnapshotTests/   # Per-test-class snapshots
│   │   └── UninstallSheetSnapshotTests/
│   ├── SearchServiceTests.swift
│   ├── ApplicationIndexerTests.swift
│   ├── ClipboardManagerTests.swift
│   ├── FuzzyMatcherTests.swift
│   ├── LauncherModelTests.swift
│   ├── SearchFlowIntegrationTests.swift
│   ├── ClipboardFlowIntegrationTests.swift
│   ├── SnapshotTests.swift
│   ├── AccessibilityTests.swift
│   └── Uninstall*Tests.swift    # See "Uninstall Tests" below
│
├── .githooks/
│   ├── lib/                 # generic checks (copied from the dotf template)
│   ├── pre-commit.d/        # Format and lint checks (macOS only, fail elsewhere)
│   └── pre-push.d/          # Build and test checks (macOS only, fail elsewhere)
│
└── scripts/
    ├── setup-hooks          # Sets core.hooksPath=.githooks for this clone
    ├── wm-scenarios.sh      # Window manager scenario checks (run by make test)
    ├── coverage-report.sh   # Local coverage reporting
    └── coverage-badge.py    # Coverage badge generation
```

---

## Running Tests

### Run All Tests

```bash
swift test
```

### Run Tests with Verbose Output

```bash
swift test -v
```

### Run a Specific Test Class

```bash
swift test --filter SearchServiceTests
```

### Run a Specific Test Method

```bash
swift test --filter SearchServiceTests.testExactMatchScoresHighest
```

### Run Tests with Code Coverage

```bash
swift test --enable-code-coverage
```

### Build Before Testing (Recommended)

Running `swift build` before `swift test` provides faster feedback on
compilation errors:

```bash
swift build && swift test
```

---

## Test Categories

### Unit Tests

Unit tests verify individual components work correctly in isolation using mock
dependencies.

| Test File                       | Component            | What It Tests                                      |
| ------------------------------- | -------------------- | -------------------------------------------------- |
| `SearchServiceTests.swift`      | `SearchService`      | Fuzzy matching algorithm, scoring, result ordering |
| `ApplicationIndexerTests.swift` | `ApplicationIndexer` | Directory scanning, .app detection, deduplication  |
| `ClipboardManagerTests.swift`   | `ClipboardManager`   | Clipboard monitoring, history limits, persistence  |

### Integration Tests

Integration tests verify multiple components work together correctly.

| Test File                             | Components                                      | What It Tests                   |
| ------------------------------------- | ----------------------------------------------- | ------------------------------- |
| `SearchFlowIntegrationTests.swift`    | FileSystem + ApplicationIndexer + SearchService | End-to-end search flow          |
| `ClipboardFlowIntegrationTests.swift` | Pasteboard + ClipboardManager + FileSystem      | Clipboard capture and retrieval |

### UI Tests

UI tests verify window behavior and user interaction handling.

| Test File                  | Component                                              | What It Tests                                                       |
| -------------------------- | ------------------------------------------------------ | ------------------------------------------------------------------- |
| `LauncherModelTests.swift` | `LauncherModel`, `LauncherController`, `LauncherPanel` | Show/hide, mode switching, selection, panel key routing, activation |
| `FuzzyMatcherTests.swift`  | Match runs                                             | Which characters a query highlights                                 |

### Snapshot Tests

Snapshot tests capture visual state and detect regressions.

| Test File             | What It Captures                                                                                                      |
| --------------------- | --------------------------------------------------------------------------------------------------------------------- |
| `SnapshotTests.swift` | Empty state, search results, clipboard mode, preview pane, row selection. Each case has a light and a dark reference. |

### Accessibility Tests

Accessibility tests ensure the UI works with VoiceOver and keyboard navigation.

| Test File                  | What It Tests                                                                  |
| -------------------------- | ------------------------------------------------------------------------------ |
| `AccessibilityTests.swift` | Row labels and hints, panel label, hosted AppKit controls, keyboard navigation |

### Window manager scenario checks

The window manager lives in six targets beside the app, and it is off by
default. [AGENTS.md](../AGENTS.md#targets) lists the targets and what each may
import.

A scenario check runs a tool as a user does and compares its output and its
exit status with the expected result. The checks are in
`scripts/wm-scenarios.sh`. `make test` runs them after the Swift suite, so the
`pre-push` hook runs them on each pushed tip. To run them alone:

```bash
make wm-scenarios
```

| Scenario                                           | Passes when                                            |
| -------------------------------------------------- | ------------------------------------------------------ |
| `wm-sim --version`                                 | It prints `wm-sim` and the model version.              |
| `wm-sim` with no argument                          | It prints the usage text and exits 64.                 |
| `wm-sim` with an unknown flag                      | It prints the usage text and exits 64.                 |
| `wm-sim --version` with an extra argument          | It prints the usage text and exits 64.                 |
| `wm-sim` with a file that does not exist           | It says it cannot read the file and exits 66.          |
| `wm-sim --fuzz 0`, or a seed of `x`                | It prints the usage text and exits 64.                 |
| `wm-sim --fuzz-config 0`                           | It prints the usage text and exits 64.                 |
| `wm-sim --fuzz-gesture 0`                          | It prints the usage text and exits 64.                 |
| `wm-sim --fuzz-session 0`                          | It prints the usage text and exits 64.                 |
| Each file in `Tests/WMScenarios/`                  | The output equals its `.expected` file.                |
| Each file in `Tests/WMScenarios/invalid/`          | It prints the one expected error, exits 65.            |
| `wm-sim --check-defaults`                          | Every default binding parses and matches expected.     |
| `wm-sim --check-config` on example TOML            | Example config matches built-in defaults identically.  |
| Each file in `Tests/WMScenarios/config/`           | Parsed summary matches its `.expected` file.           |
| Each file in `Tests/WMScenarios/config/invalid/`   | It prints the expected line-numbered error, exits 65.  |
| `wm-sim --fuzz-config 10000`                       | Random/adversarial TOML never crashes or breaks rules. |
| Each file in `Tests/WMScenarios/gestures/`         | Replayed gesture output equals its `.expected` file.   |
| Each file in `Tests/WMScenarios/gestures/invalid/` | It prints the expected error, exits 65.                |
| `wm-sim --fuzz-gesture 10000`                      | Random/adversarial touch frames keep all latch rules.  |
| `wm-sim --fuzz-session 10000`                      | Session round-trips and broken snapshots fail closed.  |
| `wm-sim --fuzz 100000`                             | Every rule holds after each random input.              |
| `wmctl` with no request                            | It prints the usage text and exits 64.                 |
| `wmctl` with a request it does not know            | It prints the usage text and exits 64.                 |
| `wmctl query` with no build listening              | It says no build listens and exits 69.                 |
| `wmctl` with a socket path that is too long        | It refuses the path and exits 64.                      |

The model version is `WMVersion.current` in `Sources/WMCore`. It is apart from
the app version in `Resources/Info.plist`.

#### Scenario files

The window manager model is one value. `reduce` takes the state and one input,
and returns the next state and the effects for real windows. A scenario file is
a list of inputs. `wm-sim <file>` runs them with no real window and prints the
screen after each line. The run fails when the output is not equal to the
`.expected` file beside the scenario.

| Scenario file                      | Passes when                                                                  |
| ---------------------------------- | ---------------------------------------------------------------------------- |
| `three-way-split.scn`              | Three windows tile the screen exactly.                                       |
| `zoom-in.scn`                      | The zoomed window gets the full screen. The others are hidden.               |
| `zoom-create.scn`                  | The slot of the zoomed window holds three windows after zoom out.            |
| `deep-zoom.scn`                    | After 50 zoom levels and back, the first layout returns.                     |
| `grid-walk.scn`                    | After 1000 grid moves and a jump back, one workspace exists.                 |
| `destroy-zoomed.scn`               | The view moves to the parent. The focus lands on a sibling.                  |
| `zoom-out-at-root.scn`             | Nothing changes and no effect is made.                                       |
| `tree-edits.scn`                   | Split, move, resize and focus change the tree as the file says.              |
| `workspaces.scn`                   | A sent window is hidden. The view follows the system focus.                  |
| `gaps.scn`                         | Windows keep the gaps from the screen edge and from each other.              |
| `large-gaps.scn`                   | A gap larger than a window leaves it on the screen with no area.             |
| `zoom-split.scn`                   | A split asked for on a zoomed window sets where the next opens.              |
| `weight-drift.scn`                 | After 600 rounds of resize and send, the windows keep their area.            |
| `resize-floor.scn`                 | A window at its smallest size stays there and can still grow.                |
| `minimum-size.scn`                 | A window gets the size it accepts. Its neighbors share the rest.             |
| `workspace-switch.scn`             | 20 switches keep frames exact, named jumps work, empty cells clean up.       |
| `workspace-send.scn`               | Sent windows hide immediately and the source workspace re-tiles cleanly.     |
| `focus-follow.scn`                 | External focus switches workspaces, widens zoom, and cleans empty cells.     |
| `zoom-multi-workspace.scn`         | Zooming and creating on workspace 3 matches scenario 3 across workspaces.    |
| `multi-display.scn`                | Synced multi-display workspaces, per-display trees, evacuation, reconnect.   |
| `display-focus-move.scn`           | `focus display`, `move display`, spatial ties, cross-display drag events.    |
| `display-fullscreen.scn`           | Native full-screen exit returns to original display or primary + reconnect.  |
| `display-main-migration.scn`       | Main-Display unplug consolidation, reconnect resurrection, Main switch.      |
| `native-fullscreen.scn`            | Native full-screen leave expands siblings and exit returns to exact slot.    |
| `session-replay-same-boot.scn`     | Same-boot replay restores workspaces, zoom, weights, and focus identically.  |
| `session-replay-reboot.scn`        | Cross-reboot replay falls back to bundle+ordinal and prunes closed windows.  |
| `session-replay-restarted-app.scn` | Restarted process matches by bundle+ordinal without stealing live PID slots. |
| `session-replay-fullscreen.scn`    | Full-screen enter/stay/exit while SweetMX was off keeps exact tree slots.    |
| `app-rule-placement.scn`           | Workspace-first pinned rule affinity, pin fallback, and replay parity.       |

The first seven are the proof that the window manager plan asks for. The run
fails when one of them is missing.

`Tests/WMScenarios/gestures/` holds the 20 real MacBook trackpad JSONL captures
from the S1 spike (`01-swipe-left-4.jsonl` through `20-pinch-out-4.jsonl`) plus
synthetic negative and latch checks (`21-two-finger-scroll.jsonl` through
`28-two-placements.jsonl`). In S1 captures `10-swipe-up-4.jsonl`,
`12-swipe-up-4.jsonl`, and `13-swipe-down-4.jsonl`, the recorded vertical motion
went the opposite direction (`dy = -0.315`, `-0.313`, `+0.379`), so their
`.expected` files match the actual touch coordinates (`swipe-down-4`,
`swipe-down-4`, `swipe-up-4`). `Tests/SweetMXTests/TouchGestureTests.swift`
verifies the renamed-symbol and missing-framework fail-closed fallback,
single-warning latch, key-binding isolation, and read-only system gesture
conflict detection.

One line is one input. A line that starts with `#` is a comment.

| Line                                 | Input                                                        |
| ------------------------------------ | ------------------------------------------------------------ |
| `create`                             | A window opens. Windows get the numbers 1, 2, 3 in order.    |
| `create-on <display> [<name \| x y>]`| A window opens on that display (in current or named cell).   |
| `create-at <name \| x y>`            | A window opens directly in that workspace (app rules).       |
| `create-app <pid> <bundle \| -> ...` | A window opens with app identity, optional `d=`/`r=` rules.  |
| `drag-display <window> <display>`    | A tiled window was dragged onto another connected display.   |
| `destroy <window>`                   | A window closes.                                             |
| `focused <window>`                   | The system gave the focus to a window.                       |
| `screen <x> <y> <width> <height>`    | The focused display changed. The start is `0 0 1920 1080`.   |
| `displays <id x y w h>...`           | Connected display topology changed (connect, unplug, resize) |
| `fullscreen-enter <window>`          | Window entered native macOS full screen and left the tree.   |
| `fullscreen-exit <window>`           | Window exited native macOS full screen back to its slot.     |
| `min <window> <width> <height>`      | A real window accepts no frame below that size.              |
| `focus <direction>`                  | Focus the window in that direction.                          |
| `focus display <dir \| next \| prev>`| Focus another connected display spatially or cyclically.     |
| `move <direction>`                   | Move the focused window one step. A swap keeps its size.     |
| `move display <dir \| next \| prev>` | Move the focused window to another connected display.        |
| `split horizontal` or `vertical`     | The next window opens beside the focused one on that axis.   |
| `resize <direction> <amount>`        | Grow the focused window by that part of its split.           |
| `zoom in` or `zoom out`              | Go one level into the tree, or one level out.                |
| `grid <direction>`                   | Go to the next workspace on the grid.                        |
| `goto <x> <y>`                       | Go to the workspace at that cell.                            |
| `send <x> <y>`                       | Send the focused window to the workspace at that cell.       |
| `repeat <count> <input> ; <input>`   | Run the inputs that many times, then print one result.       |
| `gaps <inner> <outer>`               | Set the gaps. Only as the first line that does something.    |
| `app <window> <pid> <bundle \| ->`   | Attach process ID and bundle metadata to a scenario window.  |
| `session-save <boot \| ->`           | Capture a validated `WMSessionSnapshot` for the given boot.  |
| `session-replay <boot \| -> ...`     | Replay the saved snapshot against the listed live windows.   |

A direction is `left`, `right`, `up` or `down`. Each result block has these
lines:

```text
> zoom in
grid 0,0 workspaces 1 zoom 1
tree h(1 @2* 3)
frame 2 0 0 1920 1080
hidden 1 3
effects 3
  hide 1
  hide 3
  frame 2 0 0 1920 1080
```

- `grid` shows the current cell, the number of workspaces, and the zoom depth.
- `tree` shows the splits as `h(...)` and `v(...)`. `@` marks the node that
  fills the screen. `*` marks the focused window.
- `frame` shows a visible window as `x y width height`, in whole points.
- `effects` lists what the platform layer must do. A `repeat` line shows the
  count only.

To add a scenario, write the `.scn` file and record its output:

```bash
cd Tests/WMScenarios
swift run wm-sim my-case.scn > my-case.expected
```

Read the expected file line by line before you commit it. The file is the
proof, so a wrong line in it makes a wrong layout pass.

The model gives each window a smallest size, `Size.smallestWindow` (100 x 60
points). A real window that refuses a smaller frame reports its own limit with
`min`. While the screen has room, each window gets at least its smallest size
and its neighbors share the rest. With no room, the windows share the screen by
their smallest sizes, as in `deep-zoom.expected`. A real window can then be
larger than its frame and overlap a neighbor.

#### Property run

`wm-sim --fuzz <steps>` applies random inputs and checks the rules in
`Sources/WMCore/StateCheck.swift` after each one:

- Every window is in the tree once.
- `viewRoot` and `focus` name existing nodes, and the focus is inside the view.
- Each split has a child, and its weights keep one scale.
- Connected displays hold valid geometry, primary/focused IDs, no disconnected
  display trees, and clean evacuation records.
- The synced active workspace cell exists, no inactive workspace is empty, and
  no empty display tree is stored.
- Native full-screen slots never duplicate a tree window or leak into presentation.
- `nodeIDs.next` stays strictly greater than every `NodeID` in the grid and
  full-screen slots.
- Visible frames never overlap on a display.
- Visible frames stay on their display. With no gaps, they cover all of it.
- A size limit names a window in the tree or full-screen slot. While a display's
  view has room, each visible window has at least its smallest size.
- Every window across all workspaces appears in either visible frames (inside
  an active display view) or hidden windows, never both and never missing.

It also applies the effects of each step to a copy of the screen. The copy must
equal what the state shows, so no input can forget to move or hide a window.
Before the run, it gives the check one broken state for each rule. The run
fails if the check misses one.

The run has five parts of equal length. Each part starts from an empty state
with its own gaps: none, a usual size, an inner gap with no outer gap, a gap
larger than the screen, and a very large number.

The seed is fixed, so each run uses the same inputs. A failure prints the
seed, the step and the step count. Use the same three to see it again. To
try other inputs:

```bash
swift run wm-sim --fuzz 100000 --seed 7
```

`wm-sim`, `wmctl` and `wm-windows` are never in `SweetMX.app`. `make bundle`
fails when the bundle holds any program but the app executable, in any folder.
`make bundle-check` runs the same check on a bundle that exists.

### Control socket (development builds only)

A development build listens on a Unix socket, so `wmctl` can read the window
manager's state and send it commands. The code is in `#if DEBUG`. The release
program must not hold it: a socket that moves windows on request is an attack
surface. `make release-check` builds the release program and reads its symbols
and its text to prove that. `make bundle` and the `pre-push` hook run it.

The socket is for the user who started SweetMX only. Its folder has mode 0700,
the socket has mode 0600, and the build refuses a caller with another user ID.
`SWEETMX_WM_SOCKET` sets the path; the folder must exist with mode 0700.

| Request                                    | Result                                                        |
| ------------------------------------------ | ------------------------------------------------------------- |
| `wmctl query`                              | JSON: status, tiling area, model state, each window's frames. |
| `wmctl do <command>`                       | Runs one model command (as in a scenario file), then `query`. |
| `wmctl scope <pid>...`, `wmctl scope none` | Limits tiling to these processes, or removes the limit.       |
| `wmctl on`, `wmctl off`                    | Turns tiling on or off for this run; the setting stays.       |
| `wmctl reload`                             | Reloads `window-manager.toml` and swaps bindings atomically.  |
| `wmctl launcher`                           | Opens and closes the launcher; prints the time in ms.         |
| `wmctl fault permission`                   | Acts out a withdrawn permission.                              |
| `wmctl fault crash`                        | Makes the build crash, to prove that hidden windows return.   |

`wmctl` exits 0 on success, 1 when the build refuses the request, 64 for a
bad request, 69 when no build listens and 76 when the build sends no reply.

### Live window checks

`make wm-live` tiles real windows with a development build and judges the
result from outside: `wmctl query` gives the model's frames, and the window
server gives the real ones. The checks are in `scripts/wm-live/`.

```bash
make wm-live                         # all checks
make wm-live CHECKS="float crash"    # some checks
```

They need an unlocked screen, and the terminal must be allowed to control
this Mac (Privacy & Security settings). No hook can give either, so no hook
runs them. Run them before a push that changes how windows are found, moved
or given back. With a locked screen they fail at once and say so.

Each check opens its own windows with `wm-windows`, limits the build to those
processes with `wmctl scope`, gives the build a home folder of its own, starts
it with tiling off whatever setting is saved, and ends each process by its ID.
No check moves a window that it did not open.

| Check                            | Passes when                                                                                                                                              |
| -------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `tile_three`                     | Three TextEdit windows tile within 2 pt of `wmctl query`; closing the middle one makes the other two fill the screen. Writes the screenshot.             |
| `tile_and_restore`               | Helper windows tile, a window keeps its smallest width, and `wmctl off` gives each window its first frame.                                               |
| `float`                          | A Save dialog, a fixed-size window and the launcher leave the layout as it was.                                                                          |
| `app_killed`                     | After SIGKILL to an app with a tiled window, the gap closes within 1 s.                                                                                  |
| `sigterm`                        | After SIGTERM to SweetMX, each hidden window is on the screen.                                                                                           |
| `crash`                          | After a crash of SweetMX, each hidden window is on the screen.                                                                                           |
| `permission`                     | Tiling stops, the status names the cause, and the launcher opens.                                                                                        |
| `stopped_app`                    | With a tiled app stopped (SIGSTOP), the launcher opens as fast as before.                                                                                |
| `stranded`                       | A window left hidden at a stop, because its app was stopped, returns to its first frame when the app runs again.                                         |
| `stranded_restart`               | The same with tiling started again in between: the next stop gives each window its first frame, not the corner.                                          |
| `release_program`                | The release program holds no control socket code; a development build fails the same check.                                                              |
| `timing`                         | `make benchmark-windows` passes; see [PERFORMANCE.md](PERFORMANCE.md).                                                                                   |
| `hotkeys_defaults`               | Synthetic key events for default bindings update state and `lastHotkey` in `wmctl query`.                                                                |
| `hotkeys_reload`                 | Broken config reload reports one line-numbered error and keeps old bindings; valid reload swaps atomically.                                              |
| `hotkeys_unbound_text`           | 200 unbound characters typed into TextEdit all arrive untouched.                                                                                         |
| `hotkeys_switch_off`             | `Cmd+1` is intercepted while tiling is on, and reaches the focused app after `wmctl off`.                                                                |
| `hotkeys_launcher`               | `Cmd+Space` and `Opt+Space` still open App Search and Clipboard History while tiling is on.                                                              |
| `hotkeys_timing`                 | Median latency from synthetic key press to command dispatch (no window moves) is under 5 ms.                                                             |
| `grid_switch`                    | 3 windows on workspace 1 + 2 on workspace A across 20 switches keep exact frames with the opposite workspace hidden and live menu bar updates.           |
| `zoom_create`                    | Zoom in, open 2 windows, zoom out matches `wm-sim` scenario 3 within 2 pt and captures `p4-zoom-before.png` / `p4-zoom-after.png`.                       |
| `grid_empty_cell`                | Moving up into `(0,-1)`, opening a window, moving down and back preserves the window and updates the unnamed menu bar label.                             |
| `app_search_workspace`           | Picking a running TextEdit on workspace 1 via App Search while on workspace A switches SweetMX directly to workspace 1.                                  |
| `clipboard_paste_zoomed`         | Pasting from Clipboard History while zoomed lands in the zoomed window without disturbing `viewRoot` or revealing hidden siblings.                       |
| `quit_zoomed_restore`            | Quitting SweetMX while zoomed on workspace B restores every window across all workspaces to its original frame.                                          |
| `close_hidden_sibling`           | Closing or minimizing a visible window never jumps to a hidden sibling, recovers OS focus onto a visible sibling, and keeps post-grace switches.         |
| `sigkill_multi_workspace_rescue` | `SIGKILL` while zoomed across 3 workspaces writes `0600`/`0700` `wm-rescue.json`; restarting with tiling off restores every window and deletes the file. |
| `native_fullscreen_roundtrip`    | Toggling native macOS full screen removes the middle window so siblings fill the screen; exiting returns it to its exact middle slot.                    |
| `app_rule_placement`             | `[[rules]]` places TextEdit onto workspace `W` at start, then live reload to `float = true` releases it cleanly from the tree.                           |
| `display_reconcile_smoke`        | `wmctl query` reports connected displays synced on one active workspace across switches and live gap reloads.                                            |
| `multi_display_synced`           | Verifies `focus display`, `move display`, synced switches, and cross-display drag settle (full dual-display or single-display safe no-ops).              |
| `screen_lock_and_overlap_heal`   | Re-hides escaped hidden windows, snaps overlapping tiles back, and preserves all workspaces across lock, wake-while-locked, and unlock.                  |

`tile_three` uses TextEdit, which another window manager would also move. When
AeroSpace runs, the check stops unless `WM_LIVE_USE_OTHER_MANAGER=1` lets it
tell AeroSpace to leave those three windows alone. No other window changes.
`WM_LIVE_EVIDENCE` sets the folder for the screenshot (default
`.build/wm-live/evidence`).

The `permission` check acts the loss out inside the build. It does not remove
the real permission. To check the real path by hand: turn **Window Manager**
on, remove SweetMX from the list in Privacy & Security settings, and wait five
seconds. Tiling must stop, the menu must show
**Window Manager Needs Permission…**, and app search must still open. macOS
then refuses each move, so a window stays where it was: a window that was
hidden at the corner of the screen stays there until the app moves it or
SweetMX gets the permission again.

### Quick Scratchpad real-app dogfooding

`make scratchpad-dogfood` launches the debug `SweetMX` executable in an
isolated `#if DEBUG` dogfood mode (`Sources/SweetMX/Scratchpad/Dogfood/`)
against a temporary `0700` folder, `0600` `scratchpad.md`, and ephemeral
`UserDefaults` suite without touching any running `SweetMX` process or user
data. It executes 40 scenarios across empty state/chrome, tasks/checkboxes,
bullets/ordered lists, multi-line fenced code blocks, headings/blockquotes/links,
scrolling, clipboard hardening, persistence, and recovery banners, writing
quantitative geometry/typography/contrast JSON metrics and `@2x` Retina
screenshots. See [SCRATCHPAD-DOGFOOD.md](SCRATCHPAD-DOGFOOD.md) for the full
scenario matrix, pass/fail thresholds, and visual-inspection rubric.
`make release-check` proves zero Scratchpad dogfood symbols or strings compile
into the Release binary.

### Window Manager switch (manual check)

Run a dev build (`make run`) and open the SweetMX menu. **Window Manager** must
show with no checkmark. Choose it: macOS asks for the permission if SweetMX
does not have it; with the permission, a checkmark appears and the windows of
the apps in the Dock tile. Quit and start SweetMX again: the checkmark is still
there and the windows tile again. Choose it again to turn it off: each window
returns to the frame it had. App search and the clipboard history must work the
same in both states.

Without the permission the item shows a dash, not a checkmark, and the line
below it names the cause. Choose the item in that state: the dash goes away
and macOS does not ask again.

### Paste permission (manual check)

Automatic paste needs the paste permission, which tests cannot give.
`MockEventSource` stands in for it. To check the real prompt, run a dev build
without the grant. At launch, macOS must show its permission prompt, the menu
bar icon must carry an orange dot, and **Relaunch to Enable Paste** must show an
orange icon and title. Open clipboard history and press Return on a clip: no
second prompt may appear, and the footer toast must say to allow SweetMX in
Privacy & Security settings and then relaunch it, and SweetMX must appear under
System Settings, Privacy & Security, Device Control & Data Access (macOS 27) or
Accessibility (macOS 26). After you turn the permission on, choose that item:
SweetMX restarts with its history, the item and the dot are gone, and Return
pastes into the previous app.

To check that the grant survives a rebuild, sign with the local identity
(`make local-signing` once), grant the permission, run `make install` again,
and press Return on a clip. It must paste with no new grant. If SweetMX was
granted while it had another signature, remove it with **−** and add it again
with **+** first; turning the switch off and on keeps the old signature.

---

### Uninstall Tests

The uninstall flow (see [UNINSTALL.md](UNINSTALL.md)) removes things from a
disk, so its tests follow one rule.

> **Rule:** An uninstall test never touches a real app, the real Trash, the
> real Finder, or the real home folder. A test uses a mock, or a temporary
> folder that the test makes and removes. The mock home folder is
> `/Users/testuser`. No test opens an app such as `Paper.app`.

#### Seams and mocks

Every system call of the flow goes through a protocol. The tests pass these
mocks, which you find in `Tests/SweetMXTests/Mocks/`.

| Seam | Mock | What the mock lets a test script |
| ---- | ---- | -------------------------------- |
| `FileSystemProtocol`: `trashItem`, `isWritableDirectory`, `isSymbolicLink`, `resolvingSymlinks`, `isSameItem`, `readData`, `allocatedSize` | `MockFileSystem` | The result of each Trash move (`trashItemResults`), writable folders, links, resolved paths, on-disk identity tokens (`fileResourceIdentifiers`), file data and sizes. It records each call. |
| `WorkspaceProtocol`: `runningApplications(atBundleURL:)`, `urlsForApplications(withBundleIdentifier:)`, `revealInFinder`, `open` | `MockWorkspace` | Running apps per bundle path, and the app URLs per bundle ID (script `applicationURLsByBundleID`). It records each reveal and each opened page. |
| `RunningApplicationHandle` | `MockRunningApplication` | `isTerminated`, the answer of `terminate()`, and `terminatesAfterReads` (an app that quits later, with no wait on the clock). `NSRunningApplication` cannot be made in a test. |
| `CodeIdentityProtocol` | `MockCodeIdentity` | The signed identifier of each bundle. A bundle with no script reads as unsigned. |
| `FinderTrashProtocol` | `MockFinderTrash` | The outcome per item (`setOutcome`) or for all (`defaultOutcome`). It records each request and its timeout. |

`WorkspaceProtocol` has no force-quit method, so no test can force a quit.
`UninstallExecutor` takes `quitTimeout` and `quitPollInterval` as parameters.
Tests pass small values, so a wait runs in milliseconds.

`UninstallPolicy.finderHandOffEnabled` is `true`. The executor takes the value
as a parameter, so tests cover both settings as well as pre-Finder symlink and
target refusal. `MockFinderTrash` is the only way tests reach the Finder code.
`SystemFinderTrash` itself has no automated test that sends an event to the
real Finder; its error mapping, timeout clamping, and URL validation are tested
directly.

#### Test files

| Test File | What It Proves |
| --------- | -------------- |
| `UninstallTargetResolverTests.swift` | Which apps SweetMX accepts or refuses: links, system apps, required Apple apps, SweetMX itself, a bad bundle ID or Info.plist. It also proves the identity check and the clean display name. |
| `RelatedItemScannerTests.swift` | Which Library items the scan lists, which rows it locks, and in which order the lock reasons apply. It also proves the Homebrew cleanup list rules. |
| `UninstallNoticeTests.swift` | The Homebrew command, the vendor notices, and the blocks for a system extension. A listing error blocks. |
| `UninstallExecutorTests.swift` | What moves and in which order. It proves the app quit wait, the checks right before each move, and that one failure does not stop the next item. It proves that `removeItem` is never called. |
| `UninstallExecutorRealFileSystemTests.swift` | The last safety gate on a real temporary folder, where a link in the middle of a path or on an app right before Finder hand-off must stop the move. The Trash move is a recording stub and the Finder hand-off uses `MockFinderTrash`. |
| `SystemUninstallSeamsTests.swift` | The system implementations of the seams (links, permissions, sizes, signatures) on a temporary folder. It never calls the real Trash move. |
| `UninstallSheetModelTests.swift` | The decisions of the sheet: the two-way choice, `⌘A`, locked rows, the button text, and that only ticked, unlocked rows reach the executor. |
| `UninstallSheetFixture.swift` | A scripted Mac (one app, its Library items, a cask receipt) that the model tests and the snapshots share. It has no tests. |
| `UninstallSheetSnapshotTests.swift` | The look of the sheet and the result view, in light and dark. See below. |
| `LauncherModelTests.swift` | The `⌘U` key: it works in app search only, it ignores a repeat, and it passes through in clipboard mode. |

#### Uninstall sheet snapshots

`UninstallSheetSnapshotTests` renders seven states: app only, all related
files, many rows, two notices with the administrator line, a blocked app, an
app that needs an administrator, and a result with one failure. Each state has
a light and a dark reference. Each test also checks that the sheet is not
taller than the launcher panel.

The tests use the `launcherSnapshotMode` environment value and the `en_US`
locale. The fixture pins the sizes. The tests skip when `CI` is `true`.
The references live here:

```text
Tests/SweetMXTests/__Snapshots__/UninstallSheetSnapshotTests/{testMethodName}.{light|dark}.png
```

To record the references again, set `RECORD_SNAPSHOTS` to `1` or `true`:

```bash
RECORD_SNAPSHOTS=1 swift test --filter UninstallSheetSnapshotTests
```

Recording rewrites every reference that the filter selects. Record on the
development Mac, because fonts and colors differ between macOS releases.

1. Run the command above.
2. Open the changed images. Check that each change is intended, and that the
   images show no real path or personal data.
3. Run `swift test --filter UninstallSheetSnapshotTests` without the flag. It
   must pass.
4. Commit the new images with the change that caused them.

## Dependency Injection

SweetMX uses protocol-based dependency injection to enable testing without
system interactions.

### Protocol Pattern

Each external dependency has:

1. **A Protocol** defining the interface (in `Sources/SweetMX/Protocols/`)
2. **A System Implementation** using real system APIs (in
   `Sources/SweetMX/System/`)
3. **A Mock Implementation** for testing (in `Tests/SweetMXTests/Mocks/`)

### Example: FileSystemProtocol

```swift
// Protocol (Sources/SweetMX/Protocols/FileSystemProtocol.swift)
protocol FileSystemProtocol {
    var homeDirectoryForCurrentUser: URL { get }
    func fileExists(atPath path: String) -> Bool
    func contentsOfDirectory(at url: URL, ...) throws -> [URL]
    // ... other methods
}

// System Implementation (Sources/SweetMX/System/SystemFileManager.swift)
final class SystemFileManager: FileSystemProtocol {
    private let fileManager: FileManager
    
    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }
    
    var homeDirectoryForCurrentUser: URL {
        fileManager.homeDirectoryForCurrentUser
    }
    // ... implementation using FileManager
}

// Mock Implementation (Tests/SweetMXTests/Mocks/MockFileSystem.swift)
final class MockFileSystem: FileSystemProtocol {
    var mockHomeDirectory: URL = URL(fileURLWithPath: "/Users/testuser")
    var existingFiles: [String: Bool] = [:]
    var directoryContents: [URL: [URL]] = [:]
    
    // Track invocations for verification
    var fileExistsAtPathCalls: [String] = []
    
    // ... implementation returning configurable values
}
```

### Injecting Dependencies

Components accept dependencies via initializer with default production
implementations:

```swift
class ApplicationIndexer {
    private let fileSystem: FileSystemProtocol
    
    // Default parameter for production use
    init(fileSystem: FileSystemProtocol = SystemFileManager()) {
        self.fileSystem = fileSystem
    }
}

// In tests:
let mockFileSystem = MockFileSystem()
let indexer = ApplicationIndexer(fileSystem: mockFileSystem)
```

---

## Writing New Unit Tests

### 1. Create the Test File

Create a new file in `Tests/SweetMXTests/` following the naming convention
`{Component}Tests.swift`:

```swift
import XCTest
@testable import SweetMX

final class MyComponentTests: XCTestCase {
    // Test setup
}
```

### 2. Set Up Mocks

Use `setUp()` to create fresh mocks for each test:

```swift
private var mockFileSystem: MockFileSystem!
private var component: MyComponent!

override func setUp() {
    super.setUp()
    mockFileSystem = MockFileSystem()
    component = MyComponent(fileSystem: mockFileSystem)
}

override func tearDown() {
    mockFileSystem = nil
    component = nil
    super.tearDown()
}
```

### 3. Configure Mock State

Set up the mock to return specific values for your test scenario:

```swift
func testFindsApplications() {
    // Configure mock
    let appsDir = URL(fileURLWithPath: "/Applications")
    let safari = appsDir.appendingPathComponent("Safari.app")
    mockFileSystem.addDirectory(at: appsDir, contents: [safari])
    mockFileSystem.existingFiles[safari.path] = true
    
    // Execute
    let result = component.scan()
    
    // Verify
    XCTAssertEqual(result.count, 1)
    XCTAssertEqual(result.first?.name, "Safari")
}
```

### 4. Verify Mock Invocations

Check that the component called the expected methods:

```swift
func testChecksFileExistence() {
    component.checkPath("/some/path")
    
    XCTAssertTrue(mockFileSystem.fileExistsAtPathCalls.contains("/some/path"))
}
```

### 5. Test Edge Cases

Always include tests for:

- Empty inputs
- Missing or invalid data
- Error conditions
- Boundary conditions

---

## Writing New Mocks

### 1. Create the Mock File

Create a new file in `Tests/SweetMXTests/Mocks/` named `Mock{Component}.swift`:

```swift
import Foundation
@testable import SweetMX

final class MockNewService: NewServiceProtocol {
    // Implementation
}
```

### 2. Add Configurable Properties

Allow tests to set expected return values:

```swift
/// Configurable return value for getData()
var mockData: Data?

/// Error to throw from getData() if set
var getDataError: Error?

func getData() throws -> Data? {
    if let error = getDataError {
        throw error
    }
    return mockData
}
```

### 3. Add Invocation Tracking

Track method calls for verification:

```swift
/// Tracks all getData() calls
var getDataCalls: Int = 0

func getData() throws -> Data? {
    getDataCalls += 1
    // ... rest of implementation
}
```

### 4. Add Helper Methods

Provide convenient methods for common operations:

```swift
/// Clears all recorded invocations
func resetInvocations() {
    getDataCalls = 0
    // ... reset other tracking
}

/// Simulates external change
func simulateChange(data: Data) {
    mockData = data
    // ... update state
}
```

---

## Snapshot Testing

SweetMX uses
[swift-snapshot-testing](https://github.com/pointfreeco/swift-snapshot-testing)
for visual regression testing.

### How It Works

1. Each test hosts the SwiftUI launcher at its panel size.
2. The test renders it once in the light look and once in the dark look.
3. The test compares each image with its reference. It fails if they differ.

The snapshot suite sets the `launcherSnapshotMode` environment value. In this
mode every glass surface becomes a fixed opaque background. Real glass shows
what is behind the panel and follows the display profile, so its pixels change
from one machine to the next. The references check layout, text, selection, and
content colors. They do not check the glass material.

> Note: Image snapshots can differ across macOS/Xcode versions due to font/color
> rendering. `SnapshotTests` run only on macOS 26 or later, and they skip when
> `CI` is `true`.

### Snapshot File Location

Reference images are stored in:

```text
Tests/SweetMXTests/__Snapshots__/SnapshotTests/{testMethodName}.{light|dark}.png
```

### Updating Snapshots

A missing reference makes the test fail and writes the image. To change
references on purpose, record them:

```bash
RECORD_SNAPSHOTS=1 swift test --filter SnapshotTests
```

`RECORD_SNAPSHOTS` accepts `1` or `true`. Recording rewrites every reference
that the filter selects.

1. Run the command above.
2. Open the changed images and check that the change is intended.
3. Run `swift test --filter SnapshotTests` without the flag. It must pass.
4. Commit the new images with the change that caused them.

---

## Local Checks (Git Hooks)

SweetMX has no push or pull-request CI. Every check runs on the developer's Mac
through tracked git hooks, which saves macOS Actions minutes (billed at 10x).

### Setting Up Hooks

Run once per clone:

```bash
make hooks   # same as ./scripts/setup-hooks
```

`scripts/setup-hooks` sets the local `core.hooksPath=.githooks`; it needs
nothing outside this repo. Each hook runs the generic checks first (sign-off,
message structure, gitleaks secret scan, signed commits on push), then every
script in `.githooks/<hook>.d/`. `pre-push` checks signature, sign-off,
message and secrets on each pushed commit, and runs the scanners, build,
tests and performance gate once on each pushed tip. The gate is described in
[PERFORMANCE.md](PERFORMANCE.md).

### What the Hooks Run

| Hook                   | Checks                                                                                                         |
| ---------------------- | -------------------------------------------------------------------------------------------------------------- |
| `pre-commit`           | gitleaks (staged), `make format-check`, `make lint`                                                            |
| `pre-push`, per commit | sign-off, signature, message, gitleaks                                                                         |
| `pre-push`, per tip    | `make format-check lint audit-swift-dependencies swift-sast duplication`, `swift build`, `make test benchmark` |

`make swift-sast` runs the rules in `.semgrep-swift.yml` on `Sources`,
`Resources` and the Swift scripts. Inline `nosemgrep` comments are ignored;
an exception must be a reviewed `paths.exclude` in the rule. One exists: the
console output rule leaves out `Sources/wm-sim`, because a command-line tool
gives its result on standard output. Semgrep's Swift
parser skips some newer syntax; the scan lists each skipped span and fails
when a span is longer than `MAX_SKIPPED_LINES` in `scripts/swift-sast.sh`.
`make duplication` fails on any duplicated block in production Swift; tests
are not scanned. Format, lint, SAST and duplication all read the whole
`Sources` folder, so they cover the window manager targets too.

The Swift checks need macOS; on other systems they fail with a clear reason.

### Bypassing Hooks

Do not use `git commit --no-verify` or `git push --no-verify`: nothing else
checks the code before review.

### Disabling Hooks

All checks must pass before a push; there is no supported way to disable them.

---

## Code Coverage

### Viewing Coverage Locally

Use the coverage script for easy local viewing:

```bash
# Per-file coverage report
./scripts/coverage-report.sh

# Summary only
./scripts/coverage-report.sh --summary

# Interactive HTML report (opens in browser)
./scripts/coverage-report.sh --html

# Raw JSON data
./scripts/coverage-report.sh --json
```

### Manual Coverage Commands

```bash
# Run tests with coverage
swift test --enable-code-coverage

# Get coverage JSON path
swift test --show-codecov-path

# Generate text report
BIN_PATH=$(swift build --show-bin-path)
xcrun llvm-cov report \
  "${BIN_PATH}/SweetMXPackageTests.xctest/Contents/MacOS/SweetMXPackageTests" \
  -instr-profile="${BIN_PATH}/codecov/default.profdata" \
  -ignore-filename-regex='.build|Tests'
```

### Coverage in CI

The CI pipeline automatically:

1. Runs tests with coverage enabled
2. Generates a coverage report
3. Creates a coverage badge artifact
4. Displays coverage percentage in the workflow summary

### Coverage Goals

While there's no enforced minimum, aim for:

- **80%+** coverage for core business logic (SearchService, ApplicationIndexer,
  ClipboardManager)
- **60%+** overall line coverage
- Focus on testing important code paths over hitting percentage targets

---

## Best Practices

### General

- Run `swift build` before `swift test` for faster feedback
- Use descriptive test method names: `test{Scenario}_{ExpectedBehavior}`
- Keep tests focused - one assertion concept per test
- Clean up in `tearDown()` to prevent test pollution

### Mocks

- Create fresh mocks in each test's `setUp()`
- Use helper methods to reduce mock configuration boilerplate
- Track invocations only when you need to verify calls

### Async/Timer-Based Tests

Some tests involve timers (e.g., ClipboardManager's polling). For these:

```swift
// Wait for timer to fire
RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.6))
```

Consider adding direct access methods for faster unit testing when appropriate.

### Snapshot Test Practices

- Use `layoutSubtreeIfNeeded()` before capturing snapshots
- Keep snapshot sizes reasonable (the default window size is fine)
- Review snapshot changes carefully before committing

---

## Troubleshooting

### Tests Fail with "No such module 'SweetMX'"

Run `swift build` first to compile the main module:

```bash
swift build && swift test
```

### Snapshot Tests Fail with a Missing Reference

A new snapshot test has no reference yet. Record it with `RECORD_SNAPSHOTS=1`
(see [Updating Snapshots](#updating-snapshots)), check the image, and run the
suite again without the flag.

### Timer-Based Tests Are Slow

ClipboardManager tests use `RunLoop.current.run(until:)` to wait for timers.
This adds ~0.5 seconds per clipboard change simulation. This is intentional for
realistic testing.

### Pre-Commit Hook Not Running

Make sure this clone points at the repo hooks:

```bash
./scripts/setup-hooks
git config --show-origin --get core.hooksPath
# Should print .githooks from .git/config
```
