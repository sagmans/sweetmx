# Window Manager & Real-App Testing

This guide details SweetMX's window manager scenario oracles, property and
session fuzzers, development control socket, live desktop checks, and Quick
Scratchpad dogfooding entry points. For XCTest suites and Git hooks, see
[TESTING.md](TESTING.md).

## Contents

- [Scenario Checks](#scenario-checks)
- [Scenario Files](#scenario-files)
- [Property and Session Fuzzing](#property-and-session-fuzzing)
- [Control Socket (Development Builds Only)](#control-socket-development-builds-only)
- [Live Window Checks](#live-window-checks)
- [Quick Scratchpad Real-App Dogfooding](#quick-scratchpad-real-app-dogfooding)
- [Manual Window Manager Switch Check](#manual-window-manager-switch-check)

---

## Scenario Checks

The window manager spans six targets beside `SweetMX` (`WMCore`, `WMPlatform`,
`WMControl`, `wm-sim`, `wmctl`, `wm-windows`) and is off by default; see
[AGENTS.md](../AGENTS.md#targets).

`scripts/wm-scenarios.sh` runs the tools as a user does and compares stdout,
stderr, and exit codes against golden outputs. `make test` runs it after the
Swift suite (and therefore `pre-push` runs it on every pushed tip). Run it
standalone with:

```bash
make wm-scenarios
```

| Scenario | Passes When |
| --- | --- |
| `wm-sim --version` | Prints `wm-sim` and `WMVersion.current` (`Sources/WMCore/WMTypes.swift`) |
| `wm-sim` missing/unknown flag or extra `--version` arg | Prints usage and exits `64` |
| `wm-sim` nonexistent file | Reports read failure and exits `66` |
| `wm-sim --fuzz* 0` or non-numeric seed | Prints usage and exits `64` |
| Each `.scn` in `Tests/WMScenarios/` | Output equals its sibling `.expected` file |
| Each file in `Tests/WMScenarios/invalid/` | Prints the expected error and exits `65` |
| `wm-sim --check-defaults` | Every default binding parses and matches `defaults.golden` |
| `wm-sim --check-config Resources/window-manager.example.toml` | Example TOML matches built-in defaults identically |
| Each file in `Tests/WMScenarios/config/` and `config/invalid/` | Parsed summary or line-numbered error (`65`) matches `.expected` |
| `wm-sim --fuzz-config 10000` | Adversarial TOML never crashes or violates parser rules |
| Each file in `Tests/WMScenarios/gestures/` and `gestures/invalid/` | Replayed gesture stream or error (`65`) matches `.expected` |
| `wm-sim --fuzz-gesture 10000` | Adversarial touch frames preserve every gesture latch invariant |
| `wm-sim --fuzz-session 10000` | Session round-trips preserve layouts; malformed snapshots fail closed |
| `wm-sim --fuzz 100000` | Every invariant in `StateCheck.swift` holds after each random input |
| `wmctl` missing/unknown request or overlong socket path | Prints usage/refusal and exits `64` |
| `wmctl query` with no listening build | Reports no listener and exits `69` |

`WMVersion.current` in `Sources/WMCore/WMTypes.swift` tracks the model version
separately from the app bundle version in `Resources/Info.plist`.

---

## Scenario Files

`WMState` is a pure value and `reduce(state, input)` is the only transition
function, returning the next state plus platform `Effect` values. Prove every
model change with a `.scn` / `.expected` pair under `Tests/WMScenarios/`, not a
unit test.

| Scenario File | Passes When |
| --- | --- |
| `three-way-split.scn` | Three windows tile the screen exactly |
| `zoom-in.scn` | Zoomed window fills the screen; siblings hide |
| `zoom-create.scn` | Zoomed slot holds three windows after zoom out |
| `deep-zoom.scn` | 50 zoom levels in and back restore the original layout |
| `grid-walk.scn` | 1,000 grid moves and return leave one workspace |
| `destroy-zoomed.scn` | View widens to parent; focus lands on a sibling |
| `zoom-out-at-root.scn` | No state change and no emitted effect |
| `tree-edits.scn` | Split, move, resize, and focus update the tree as expected |
| `workspaces.scn` | Sent windows hide; view follows external focus |
| `gaps.scn` / `large-gaps.scn` | Inner/outer gaps hold; oversized gaps leave zero-area slots on screen |
| `zoom-split.scn` | Split request on a zoomed window directs where the next opens |
| `weight-drift.scn` / `resize-floor.scn` / `minimum-size.scn` | Weights stay normalized, floors hold, minimum sizes share remaining space |
| `workspace-switch.scn` / `workspace-send.scn` / `focus-follow.scn` | 20 switches keep exact frames, sends hide immediately, focus follow widens zoom |
| `zoom-multi-workspace.scn` | Zooming and creating across workspaces matches `zoom-create` |
| `multi-display.scn` / `display-focus-move.scn` / `display-fullscreen.scn` / `display-main-migration.scn` | Synced multi-display workspaces, display focus/move, drag events, Main Display unplug/reconnect |
| `native-fullscreen.scn` | Native full-screen leave expands siblings; exit restores the exact slot |
| `session-replay-{same-boot,reboot,restarted-app,fullscreen}.scn` | Same-boot PID+window match, cross-reboot bundle+ordinal match, restart safety, full-screen slot retention |
| `app-rule-placement.scn` | Workspace-first rule affinity, pin fallback, and replay parity |

`Tests/WMScenarios/gestures/` holds 20 real MacBook trackpad JSONL captures
(`01-swipe-left-4.jsonl`–`20-pinch-out-4.jsonl`) plus 8 negative/latch cases
(`21-two-finger-scroll.jsonl`–`28-two-placements.jsonl`). Captures `10`, `12`,
and `13` recorded opposite vertical deltas (`dy = -0.315`, `-0.313`, `+0.379`),
so their `.expected` files match the recorded touch vectors.
`Tests/SweetMXTests/TouchGestureTests.swift` covers missing/renamed private
framework symbols, single-warning latch behavior, and read-only system gesture
conflict checks.

### Scenario DSL

One line is one input (`#` starts a comment; directions are `left`, `right`,
`up`, `down`):

| Line | Input |
| --- | --- |
| `create` / `create-on <display> [<name \| x y>]` | Open next window (IDs `1, 2, 3...`) on current or target display/cell |
| `create-at <name \| x y>` / `create-app <pid> <bundle \| -> ...` | Open window directly via workspace/app rules (`d=`/`r=` options) |
| `drag-display <win> <display>` / `destroy <win>` / `focused <win>` | Cross-display drag, window close, external system focus |
| `screen <x y w h>` / `displays <id x y w h>...` | Display geometry or connected display topology change (default `0 0 1920 1080`) |
| `fullscreen-enter <win>` / `fullscreen-exit <win>` / `min <win> <w h>` | Native macOS full-screen transition or window minimum-size floor |
| `focus <dir>` / `focus display <dir \| next \| prev>` | Move focus between windows or displays |
| `move <dir>` / `move display <dir \| next \| prev>` | Move focused window in tree or across displays |
| `split horizontal\|vertical` / `resize <dir> <amount>` | Set next split axis or adjust split weight |
| `zoom in\|out` / `grid <dir>` / `goto <x y>` / `send <x y>` | Zoom tree, step grid, jump workspace, or send focused window |
| `repeat <count> <input> ; <input>` / `gaps <inner> <outer>` | Repeat inputs once (`gaps` must be first effective line) |
| `app <win> <pid> <bundle \| ->` / `session-save` / `session-replay` | Attach process metadata, capture `WMSessionSnapshot`, or replay live windows |

Output blocks print `> <input>`, `grid`, `tree` (`@` = `viewRoot`, `*` = focus),
whole-point `frame`, `hidden`, and platform `effects`. To add a scenario, write
`<name>.scn`, generate `<name>.expected` with
`swift run wm-sim Tests/WMScenarios/<name>.scn > Tests/WMScenarios/<name>.expected`,
and read every line before committing.

Windows default to `Size.smallestWindow` (`100 × 60 pt`). When a view fits all
minimum sizes, every window gets at least its floor; when overcrowded, windows
share space proportionally (see `deep-zoom.expected`).

---

## Property and Session Fuzzing

`wm-sim --fuzz <steps>` runs five equal stages across distinct gap regimes
(zero, typical, inner-only, wider-than-screen, extreme) and checks every rule
in `Sources/WMCore/StateCheck.swift` after each input:

- Every window appears in the tree once; `viewRoot` and `focus` exist, with
  `focus` inside `viewRoot`.
- Every split has children with normalized weights; `nodeIDs.next` exceeds all
  live and full-screen node IDs.
- Connected displays hold valid bounds, primary/focused IDs, no orphaned trees,
  and clean evacuations; inactive workspaces and display trees are never empty.
- Native full-screen slots never duplicate tree windows or leak into frames.
- Visible frames never overlap, stay within display bounds (covering the full
  display when gaps are zero), and respect minimum sizes whenever space allows.
- Every window is either visible in an active display view or hidden—never both
  and never missing—and replaying emitted effects matches state presentation.

Before fuzzing, `Fuzzer` feeds one broken state per rule and fails if
`StateCheck` misses any defect. Reproduce any seed failure with:

```bash
swift run wm-sim --fuzz 100000 --seed <seed>
```

`wm-sim --fuzz-session 10000` (driven by `Sources/wm-sim/SessionCheck.swift`
and `SessionRoundTrip.swift`) verifies round-trip replay soundness and proves
corrupt or tampered snapshots fail closed.

---

## Control Socket (Development Builds Only)

Debug builds expose an owner-only Unix socket (`0700` dir, `0600` socket, peer
UID check) controlled via `SWEETMX_WM_SOCKET` so `wmctl` can query state and
dispatch commands. All control code sits behind `#if DEBUG`; `make bundle`
refuses shipping `wm-sim`/`wmctl`/`wm-windows`, and `make release-check` proves
zero control symbols or strings compile into the Release binary.

| Request | Result |
| --- | --- |
| `wmctl query` | JSON status, displays, tiling bounds, model state, and window frames |
| `wmctl do <command>` | Applies one scenario command and prints updated `query` JSON |
| `wmctl scope <pid>...` / `wmctl scope none` | Restricts tiling to listed PIDs or clears restriction |
| `wmctl on` / `wmctl off` / `wmctl reload` | Toggles tiling for this run or atomically reloads `window-manager.toml` |
| `wmctl launcher` | Opens and closes launcher, printing latency in ms |
| `wmctl fault permission\|crash\|lock\|wake\|unlock` | Exercises permission loss, crash rescue, and lock/wake gates |

`wmctl` exits `0` on success, `1` on refusal, `64` on bad request, `69` when no
build listens, and `76` on missing reply.

---

## Live Window Checks

`make wm-live` drives real windows with a debug build and compares real
WindowServer frames against `wmctl query`. Live checks live in modular scripts
under `scripts/wm-live/`:

- `run.sh` — runner, prerequisite checks, `CHECKS` registry, and cleanup trap
- `lib.sh` — process lifecycle, simulated home, control socket, helper windows
- `lib-assertions.sh` — frame, gap-fill, visibility, and menu-bar assertions
- `lib-apps.sh` — launcher key probes, AeroSpace conflict guard, TextEdit harness
- `checks-tiling.sh`, `checks-hotkeys.sh`, `checks-workspaces.sh`,
  `checks-focus.sh`, `checks-daily.sh` — 31 focused live checks

```bash
make wm-live                         # all 31 live checks
make wm-live CHECKS="float crash"    # run selected checks
```

Live checks require an unlocked screen and Accessibility permission for the
terminal, so no Git hook runs them. Run `make wm-live` and
`make benchmark-windows` before pushing changes to window discovery, movement,
focus, or restoration. Each check isolates itself via `wmctl scope`, an isolated
`CFFIXED_USER_HOME`, and launch-arg overrides so user windows stay untouched.

| Check Group | Checks Covered |
| --- | --- |
| Tiling & rescue (`checks-tiling.sh`) | `tile_three` (writes `p2-tile-three.png`), `tile_and_restore`, `float`, `app_killed`, `sigterm`, `crash`, `permission`, `stopped_app`, `stranded`, `stranded_restart`, `release_program`, `timing` (`make benchmark-windows`) |
| Hotkeys (`checks-hotkeys.sh`) | `hotkeys_defaults`, `hotkeys_reload`, `hotkeys_unbound_text` (200 chars), `hotkeys_switch_off`, `hotkeys_launcher`, `hotkeys_timing` (`< 5 ms` median) |
| Workspaces & zoom (`checks-workspaces.sh`) | `grid_switch` (20 switches), `zoom_create` (writes `p4-zoom-{before,after}.png`), `grid_empty_cell`, `app_search_workspace`, `clipboard_paste_zoomed`, `quit_zoomed_restore` |
| Focus recovery (`checks-focus.sh`) | `close_hidden_sibling` (same-app close, cross-app close, minimize, empty-workspace hold, post-grace activation) |
| Daily safety (`checks-daily.sh`) | `sigkill_multi_workspace_rescue`, `native_fullscreen_roundtrip`, `app_rule_placement`, `display_reconcile_smoke`, `multi_display_synced`, `screen_lock_and_overlap_heal` |

If AeroSpace is active, TextEdit/helper checks fail closed unless
`WM_LIVE_USE_OTHER_MANAGER=1` permits floating only the test windows.
`WM_LIVE_EVIDENCE` overrides the screenshot folder (default
`.build/wm-live/evidence`).

To test real permission withdrawal manually, enable **Window Manager**, remove
SweetMX in **System Settings → Privacy & Security → Accessibility**, and wait
5 seconds: tiling stops, the menu shows **Window Manager Needs Permission…**,
and app search keeps working.

---

## Quick Scratchpad Real-App Dogfooding

`make scratchpad-dogfood` launches the `#if DEBUG` dogfood runner
(`Sources/SweetMX/Scratchpad/Dogfood/`) in an isolated `0700` directory with
ephemeral defaults, verifying 40 scenarios of typography, checkbox alignment,
list hanging indents, fenced code cards, WCAG contrast, clipboard hardening,
and recovery banners alongside `@2x` Retina screenshots. See
[SCRATCHPAD-DOGFOOD.md](SCRATCHPAD-DOGFOOD.md) for thresholds and the visual
rubric. `make release-check` proves no dogfood code ships in Release.

---

## Manual Window Manager Switch Check

Run `make run` and confirm **Window Manager** starts unchecked. Enable it
(granting Accessibility if prompted): Dock app windows tile and survive restart.
Disable it: every window returns to its original frame while app search and
clipboard history work unchanged throughout. Without permission, the item shows
a dash with the cause underneath; clicking it clears the dash without
re-prompting.
