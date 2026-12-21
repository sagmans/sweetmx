# Window Manager Testing

This guide covers SweetMX's window manager scenario oracles, property and
session fuzzers, `#if DEBUG` control socket, and live desktop checks. For XCTest
suites, Git hooks, and Quick Scratchpad dogfooding, see [TESTING.md](TESTING.md)
and [SCRATCHPAD-DOGFOOD.md](SCRATCHPAD-DOGFOOD.md).

## Scenario checks

The window manager spans six targets beside `SweetMX` (`WMCore`, `WMPlatform`,
`WMControl`, `wm-sim`, `wmctl`, `wm-windows`) and is off by default. See
[AGENTS.md](../AGENTS.md#targets).

`scripts/wm-scenarios.sh` runs the tools as a user does and compares stdout,
stderr, and exit codes against golden outputs. `make test` (and `pre-push`)
runs it after the XCTest suite. Run it alone with:

```bash
make wm-scenarios
```

| Check | Passes When |
| --- | --- |
| `wm-sim --version` | Prints `wm-sim` and `WMVersion.current` (`Sources/WMCore/WMTypes.swift`) |
| `wm-sim` bad flags or `--fuzz*` args | Prints usage and exits `64` |
| `wm-sim` missing scenario, config, or gesture file | Reports read failure and exits `66` |
| Each `.scn` in `Tests/WMScenarios/` | Stdout matches sibling `.expected` file |
| Each `.scn` in `Tests/WMScenarios/invalid/` | Stderr matches `.expected` and exits `65` |
| `wm-sim --check-defaults` | Built-in defaults match `defaults.golden` |
| `wm-sim --check-config Resources/window-manager.example.toml` | Example TOML matches `defaults.golden` identically |
| Each file in `Tests/WMScenarios/config/` and `config/invalid/` | Summary or line-numbered error (`65`) matches `.expected` |
| `wm-sim --fuzz-config 10000` | Adversarial TOML never crashes or breaks parser rules |
| Each file in `Tests/WMScenarios/gestures/` and `gestures/invalid/` | Replayed gesture stream or error (`65`) matches `.expected` |
| `wm-sim --fuzz-gesture 10000` | Adversarial touch frames keep every gesture latch invariant |
| `wm-sim --fuzz-session 10000` | Session round-trips preserve layouts; malformed snapshots fail closed |
| `wm-sim --fuzz 100000` | Every invariant in `StateCheck.swift` holds after each random input |
| `wmctl` missing/unknown request or overlong socket path | Prints usage/refusal and exits `64` |
| `wmctl query` with no listening build | Reports no listener and exits `69` |

`WMVersion.current` tracks the model version separately from the app bundle
version in `Resources/Info.plist`.

## Scenario files

`WMState` is a pure value and `reduce(state, input)` is its only transition
function, returning the next state and platform `Effect` values. Prove every
model change with a `.scn` / `.expected` pair under `Tests/WMScenarios/`, not a
unit test.

| Suite / Area | Coverage |
| --- | --- |
| Tree, zoom, gaps, and sizing (`Tests/WMScenarios/`) | Multi-way splits, tree edits, deep zoom nesting and destruction, weight normalization, minimum-size floors, and zero/oversized gap handling |
| Workspaces, focus, and app rules (`Tests/WMScenarios/`) | Grid navigation, workspace switching/sending, external focus follow, cross-workspace zoom, and workspace-first `[[rules]]` placement |
| Multi-display and full screen (`Tests/WMScenarios/`) | Synced workspace views, cross-display focus/move/drag, Main Display unplug/reconnect migration, and native `AXFullScreen` slot retention |
| Session replay (`Tests/WMScenarios/`) | Same-boot `(windowID, processID)` matching, cross-reboot `(bundleID, ordinal)` fallback, restart safety, and full-screen slot replay |
| Config and invalid inputs (`Tests/WMScenarios/config/`, `Tests/WMScenarios/invalid/`) | Default TOML parity (`Tests/WMScenarios/config/defaults.golden`), custom gaps/rules/bindings, line-numbered parser rejections, and malformed `.scn` errors |
| Trackpad gestures (`Tests/WMScenarios/gestures/`) | Real MacBook trackpad 4-finger swipe and 4/5-finger pinch captures (`.expected` outputs follow each capture's recorded touch vectors), 1–3 finger ignores, single-placement latch checks, and invalid frame errors |

`Tests/SweetMXTests/TouchGestureTests.swift` covers missing/renamed private
symbols, single-warning latch behavior, and read-only system gesture conflict
checks.

### Scenario DSL

One line is one input (`#` starts a comment; directions are `left`, `right`,
`up`, `down`):

| Line | Input |
| --- | --- |
| `create` / `create-on <display> [<name \| x y>]` | Open next window (IDs `1, 2, 3...`) on current or target display/cell |
| `create-at <name \| x y>` / `create-app <pid> <bundle \| -> ...` | Open window directly via workspace/app rules (`d=`/`r=` options) |
| `drag-display <win> <display>` / `destroy <win>` / `focused <win>` | Cross-display drag, window close, external system focus |
| `screen <x y w h>` / `displays <id x y w h>...` | Display geometry or topology change (default `0 0 1920 1080`, max 8 displays) |
| `fullscreen-enter <win>` / `fullscreen-exit <win>` / `min <win> <w h>` | Native full-screen transition or window minimum-size floor |
| `focus <dir>` / `focus display <dir \| next \| prev>` | Move focus between windows or displays |
| `move <dir>` / `move display <dir \| next \| prev>` | Move focused window in tree or across displays |
| `split horizontal\|vertical` / `resize <dir> <amount>` | Set next split axis or adjust split weight |
| `zoom in\|out` / `grid <dir>` / `goto <name \| x y>` / `send <name \| x y>` | Zoom tree, step grid, jump workspace, or send focused window |
| `repeat <count> <input> ; <input>` / `gaps <inner> <outer>` | Repeat inputs (`gaps` must be first effective line) |
| `app <win> <pid> <bundle \| ->` | Attach process metadata for session capture |
| `session-save <boot \| ->` / `session-replay <boot \| -> [<spec>...]` | Capture or replay `WMSessionSnapshot` (`<wid>:<pid>:<bundle\|->[,d=][,r=][,fs]`) |
| `session-replay-deferred` / `session-appear` / `session-prune` / `session-persist` | Replay with `--pending <wid>:<pid>...`, deliver late arrivals (`--exited <wid>...`), prune closed entries, and persist merged snapshots |

Output blocks print `> <input>`, `grid`, `tree` (`@` = `viewRoot`, `*` = focus),
whole-point `frame`, `hidden`, and platform `effects`. To add a scenario, write
`<name>.scn`, generate `<name>.expected`, and read every line before committing:

```bash
swift run wm-sim Tests/WMScenarios/<name>.scn > Tests/WMScenarios/<name>.expected
```

Windows default to `Size.smallestWindow` (`100 × 60 pt`). When a view fits all
minimum sizes, every window keeps its floor. When overcrowded, windows share
space proportionally (see `deep-zoom.expected`).

## Property and session fuzzing

`wm-sim --fuzz <steps>` runs five equal stages across distinct gap regimes
(zero, typical, inner-only, wider-than-screen, extreme) and checks every rule
in `Sources/WMCore/StateCheck.swift` after each input:

- Each window appears once; `viewRoot` and `focus` exist, with `focus` inside
  `viewRoot`.
- Every split holds children with normalized weights; `nodeIDs.next` stays above
  all live and full-screen node IDs.
- Connected displays hold valid bounds, primary/focused IDs, no orphaned trees,
  and clean evacuations; inactive cells and display trees are never empty.
- Native full-screen slots never duplicate tree windows or leak into screen
  frames.
- Visible frames never overlap, stay within display bounds (covering the full
  display when gaps are zero), and respect minimum sizes when space allows.
- Every window is either visible in an active display view or hidden, never both
  and never missing, and replaying emitted effects matches state presentation.

Before fuzzing, `Fuzzer` feeds one broken state per rule and fails if
`StateCheck` misses any defect. Reproduce a seed failure with:

```bash
swift run wm-sim --fuzz 100000 --seed <seed>
```

`wm-sim --fuzz-session 10000` (driven by `Sources/wm-sim/SessionCheck.swift`
and `SessionRoundTrip.swift`) tests round-trip replay soundness and verifies
that corrupt or tampered snapshots fail closed.

## Control socket (development builds only)

Debug builds expose an owner-only Unix socket (`0700` dir, `0600` socket, peer
UID check) via `SWEETMX_WM_SOCKET` so `wmctl` can query state and send
commands. All control code sits behind `#if DEBUG`. `make bundle` refuses
shipping `wm-sim`, `wmctl`, or `wm-windows`, and `make release-check` proves
zero control symbols or strings compile into the Release binary.

| Request | Result |
| --- | --- |
| `wmctl query` | JSON status, displays, tiling bounds, model state, and window frames |
| `wmctl do <command>` | Applies one scenario command and prints updated `query` JSON |
| `wmctl scope <pid>...` / `wmctl scope none` | Restricts tiling to listed PIDs or clears restriction |
| `wmctl on` / `wmctl off` / `wmctl reload` | Toggles tiling for this run or atomically reloads `window-manager.toml` |
| `wmctl launcher` | Opens and closes launcher, printing latency in ms |
| `wmctl fault permission\|crash\|lock\|wake\|unlock` | Exercises permission loss, crash rescue, and lock/wake gates |

`wmctl` exits `0` on success, `1` on refusal, `64` on bad usage or overlong
socket path, `69` when no build listens (or built without socket code), `71` on
socket OS error, and `76` on missing or incomplete reply.

## Live window checks

`make wm-live` drives real windows with a debug build, compares WindowServer
frames against `wmctl query`, and saves screenshots under `WM_LIVE_EVIDENCE`
(default `.build/wm-live/evidence`). `scripts/wm-live/run.sh` and its helper
scripts under `scripts/wm-live/` execute the check groups below:

```bash
make wm-live                         # all registered live checks
make wm-live CHECKS="float crash"    # run selected checks
```

Live checks require an unlocked screen and Accessibility permission for the
terminal, so no Git hook runs them. Run `make wm-live` and
`make benchmark-windows` before pushing changes to window discovery, movement,
focus, or restoration. Each check isolates itself via `wmctl scope`,
`CFFIXED_USER_HOME`, and launch-arg overrides so user windows stay untouched.

| Check Group | Capabilities Verified |
| --- | --- |
| Tiling and rescue (`scripts/wm-live/checks-tiling.sh`) | Multi-window tiling and original-frame restore, float rules, `SIGKILL`/`SIGTERM`/fault crash rescue, permission loss, stopped-app and stranded-window recovery, release teardown, and `make benchmark-windows` timing |
| Hotkeys (`scripts/wm-live/checks-hotkeys.sh`) | Default chord routing, atomic `window-manager.toml` reload, unbound typing pass-through, switch-off unregistration, launcher latency, and hotkey timing |
| Workspaces and zoom (`scripts/wm-live/checks-workspaces.sh`) | Repeated grid switches, zoom-in/create/restore, empty-cell switches, App Search workspace focus, Clipboard History paste while zoomed, and quit restore from zoom |
| Focus recovery (`scripts/wm-live/checks-focus.sh`) | Hidden-sibling focus fallback on same-app close, cross-app close, minimize, empty-workspace hold, post-grace activation, and no-`AXFocusedUIElement` (Chromium/Electron) selection, `send`, and follow-focus |
| Daily safety (`scripts/wm-live/checks-daily.sh`) | Multi-workspace `SIGKILL` rescue, native full-screen round-trips, workspace-first `[[rules]]` placement, multi-display sync and reconciliation, screen-lock / overlap healing, and deferred full-screen/stalled-app restart preservation |

If AeroSpace is active, TextEdit and helper checks fail closed unless
`WM_LIVE_USE_OTHER_MANAGER=1` permits floating only test windows.

To test real permission withdrawal manually, turn on **Window Manager**, remove
SweetMX in **System Settings → Privacy & Security → Accessibility**, and wait
5 seconds (engine polls every 2 seconds). Tiling stops, the menu shows
**Window Manager Needs Permission…**, and App Search keeps working.

## Manual window manager switch check

1. Run `make run` and confirm **Window Manager** starts unchecked.
2. Turn on **Window Manager** and grant Accessibility if prompted. Dock app
   windows tile and survive restart.
3. Turn off **Window Manager**. Every window returns to its original frame while
   App Search and Clipboard History work throughout.
4. Without permission, the menu item shows a dash with the cause underneath.
   Click it to clear the dash without prompting again.
