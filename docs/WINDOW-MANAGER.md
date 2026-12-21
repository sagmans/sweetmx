# Window Manager

SweetMX includes a tiling window manager beside app search and clipboard history.
It is off by default. Turn it on from the SweetMX menu bar menu.

## Menu bar, focus follow, and launcher integration

When **Window Manager** is on:

- **Menu bar indicator:** SweetMX shows the active workspace beside its menu
  bar icon: its configured name (`1`–`10`, `W`, and others) or `(x,y)` for
  unnamed cells. It appends `z<depth>` when zoomed (`1 z2`, `(0,-1) z1`).
  Turning the window manager off restores the icon-only menu bar item.
- **Dropdown status:** The SweetMX menu displays the full status line, such as
  `Workspace: 1 (0,0)` or `Workspace: 1 (0,0) z2`.
- **Follow focus:** Activating a managed window on another workspace (via
  `Cmd+Tab`, the Dock, or an app activation) switches SweetMX to that
  workspace.
- **App Search and Clipboard History:** Picking a running app in App Search
  switches to the workspace that holds its managed window. Newly launched apps
  join the active workspace. Pasting a clip from Clipboard History while zoomed
  lands in the zoomed window without changing zoom state or revealing hidden
  siblings.
- **Safe restore and crash rescue:** Turning tiling off, quitting SweetMX,
  `SIGTERM`, `SIGINT`, `SIGHUP`, fault signals (`SIGTRAP`, `SIGILL`, `SIGABRT`,
  `SIGSEGV`, `SIGBUS`, `SIGFPE`), or next-launch rescue restores every managed
  window across all workspaces and zoomed views onto a connected visible
  display. After `SIGKILL`, the next launch restores hidden windows from
  `wm-rescue.json` before tiling starts when tiling is off, or adopts saved
  pre-tiling frames directly into session replay when tiling starts on.
  Recovery clamps frames from disconnected monitors onto a connected display
  and removes `wm-rescue.json` once every window returns.
- **Session persistence and replay:** SweetMX saves the workspace grid,
  per-display split trees and weights, zoom state, active workspace, focus,
  disconnected-display evacuations, promoted secondary affinity, and native
  full-screen slots to
  `~/Library/Application Support/SweetMX/wm-session.json` (coalesced off the
  hot path and flushed on sleep, stop, and exit) and replays them on launch:
  - **Same-boot matching:** Matches live windows by verified `(windowID,
    processID)` and bundle compatibility so windows return to their exact
    split, workspace, display, and zoom state without flashing onto Workspace 1.
  - **Restarted-app and cross-reboot fallback:** Matches restarted apps and
    cross-reboot sessions deterministically by `(bundleIdentifier, ordinal)`
    without storing window titles or document paths. Unmatched windows follow
    `[[rules]]` or land in the restored active workspace.
  - **Recovery and startup guards:** `wm-session.json` keeps pre-tiling frames
    alongside `wm-rescue.json` so turning tiling off after `SIGKILL` still
    restores original frames. If Accessibility permission, a display, or an
    unlocked session is missing at launch, SweetMX leaves `wm-session.json`
    untouched until tiling starts cleanly.
  - **Deferred partial-discovery preservation:** On same-boot restarts where
    Accessibility sees only a subset of windows (for example during a native
    full-screen Space, on another Space, in a hidden app, or during a momentary
    app stall), SweetMX keeps every saved window that `WindowServer` still
    reports alive in `wm-session.json` across repeated restarts. When those
    windows become reachable, they restore into their saved workspaces, split
    trees, weights, zoom views, and full-screen slots (merging around any
    layout edits made in the meantime). Closed windows, exited processes, and
    confirmed minimized/floating windows are pruned cleanly.
- **Preference persistence:** The `WindowManager.tiling` and
  `WindowManager.gestureGuidanceShown` flags mirror atomically through
  `app-settings.json` alongside other app settings (see
  [ARCHITECTURE.md](ARCHITECTURE.md)).

## Multi-display, sleep/wake, and native full screen

- **Synced workspaces across displays:** All connected displays share one active
  workspace coordinate on the 2D grid. Each display keeps an independent tiling
  tree (`root`, `viewRoot`, `focus`) inside each workspace cell. Switching
  workspaces (`goto`, `grid`) moves every connected display together while
  keeping each window on its own display. The menu bar indicator shows the
  active workspace and the focused display's zoom depth.
- **Display focus, keyboard moves, and drag:** Run `focus display`
  (`left|right|up|down|next|prev`) to focus another connected display, and
  `move display` (`left|right|up|down|next|prev`) to move the focused window
  onto another display (focus follows the window). Dragging a tiled window onto
  another monitor reassigns it to that display's tree instead of snapping it
  back. `send` keeps a window's display assignment in the target workspace, and
  new windows stay on the display that holds their frame.
- **Connect, disconnect, Main Display switches, and resize:** Resolution or
  work-area changes re-tile visible windows. Unplugging a Main Display keeps
  every workspace, split tree, weight, and zoom state on the remaining Main
  Display (combining multi-display workspaces into horizontal splits without
  flattening internal trees), keeps inactive windows hidden via post-transition
  audits, and clamps restored frames onto connected screens. Plugging in an
  external Main Display or switching Main Display in **System Settings →
  Displays** moves or swaps the Main layout onto the new Main Display while
  keeping promoted secondary windows on the built-in display.
- **Sleep, lock screen, and wake:** SweetMX pauses Accessibility work on system
  sleep (`willSleep`), display sleep (`screensDidSleep`), screen lock
  (`com.apple.screenIsLocked` and `CGSSessionScreenIsLocked`), and Fast User
  Switching (`sessionDidResignActive`). It flushes rescue and session snapshots,
  stays paused if displays wake onto the lock screen, and reconciles displays,
  frames, and hidden windows after unlock.
- **Native macOS full screen:** Entering native full screen (`AXFullScreen`)
  removes a tiled window from the tree immediately so siblings expand. Exiting
  restores the window to its saved workspace, display, and tree slot, falling
  back to the primary display if that monitor disconnected.

## Configuration file

SweetMX reads its window manager configuration from:

```text
~/Library/Application Support/SweetMX/window-manager.toml
```

A complete annotated starting point ships in
[Resources/window-manager.example.toml](../Resources/window-manager.example.toml).
When no config file exists, SweetMX uses built-in defaults that match that
example file.

### Reloading

Press `Ctrl+Opt+R` (or choose **Reload Window Manager Config** from the menu) to
reload `window-manager.toml` without restarting SweetMX.

Reloads are atomic:

- SweetMX validates the full file and registers new Carbon hotkeys before it
  removes old ones.
- On a syntax, key, command, workspace, rule, duplicate, or shortcut-conflict
  error, SweetMX reports one diagnostic with its line number (and both line
  numbers on duplicates) while keeping old shortcuts active. File-level or
  Carbon registration failures report one diagnostic without a line number.
- If `window-manager.toml` fails at startup, SweetMX falls back to default gaps,
  default workspaces, and empty rules with zero window manager shortcuts active
  until you fix the file and reload it.
- Turning **Window Manager** off unregisters every window manager shortcut
  immediately.

### Format and parser subset

`window-manager.toml` uses a strict subset of TOML 1.0:

- Single-segment `[section]` headers (`[gaps]`, `[workspaces]`, `[bindings]`)
  and single-segment `[[rules]]` array tables
- Bare keys (`[A-Za-z0-9_-]+`), basic strings (`"..."`), and literal strings
  (`'...'`)
- Integers, finite floats, booleans, and single-line scalar arrays (`[x, y]`)
- `#` line comments and `\n` or `\r\n` line endings

Limits enforce at most `256 KiB`, `10,000` lines, `2,048` entries, `256` array
tables, `64` elements per array, and `1,024` bytes per key or string. Multi-line
strings, dotted keys, inline tables, nested arrays, root entries before headers,
bare `\r`, `inf`/`nan`, and disallowed control characters fail closed with line
numbers. `WMCore` implements this zero-dependency Swift reader instead of a
third-party TOML library so diagnostics preserve exact per-entry line numbers
and both line numbers on duplicate normalized bindings.

## Sections

See [Resources/window-manager.example.toml](../Resources/window-manager.example.toml)
for complete annotated TOML blocks for every section below.

### `[gaps]`

Optional `inner` (between split windows) and `outer` (screen edge) spacing in
points. Both default to `4` and accept finite values from `0` to `1000` (`0`
tiles edge to edge).

### `[workspaces]`

Maps workspace names to unique `[x, y]` cells (up to `256` entries). Names use
`1` to `32` ASCII characters from `[A-Za-z0-9_-]`. Coordinates stay within
`-10000...10000`, and each cell accepts at most one name so the menu label is
unambiguous. Omitting `[workspaces]` keeps the built-in map (`1`–`10` on row
`0`, and 16 letter workspaces on row `1`). If you define a custom `[workspaces]`
section without `[bindings]` and omit any default workspace, validation fails
closed until you define `[bindings]`.

### `[bindings]`

Maps up to `512` normalized keyboard chords and trackpad gestures to actions.
Each chord or gesture maps to at most one action. Omitting `[bindings]` keeps
the built-in shortcuts and gestures. Defining `[bindings]` replaces the default
table completely, so an empty `[bindings]` section unbinds every window manager
shortcut and gesture.

### `[[rules]]`

Optional per-app rules (up to `256` entries) matched strictly by macOS bundle
identifier (`app_id`). Each rule requires `app_id` (reverse-DNS ASCII
`[A-Za-z0-9_-]` segments joined by `.`, at least two segments, at most `255`
bytes, no wildcards) and an action: either `float = true` or
`workspace = "<name>"` validated against `[workspaces]` (`float = false` with
`workspace` is valid).

- Each `app_id` can appear at most once (ASCII case-insensitive). Duplicates
  fail naming both line numbers.
- Combining `float = true` with `workspace`, omitting both, naming an unknown
  workspace, or adding unknown keys fails closed with a line number.
- `float = true` applies immediately at startup and on live reload. `workspace`
  evaluates workspace-first: if the active workspace already holds a managed
  window of that app (across any connected display, zoomed view, or native
  full-screen slot, excluding floating windows), new windows tile beside focus
  in the active workspace. Otherwise they route to the named workspace without
  overriding windows moved manually with `send`.

## Allowed key names and modifiers

Keys use a fixed allowlist in [Sources/WMCore/KeyNames.swift](../Sources/WMCore/KeyNames.swift).
Names outside the table, including raw virtual key codes, fail with a line
number. Matching uses ASCII case folding.

- **Modifiers:** `cmd` (`command`), `opt` (`option`, `alt`), `ctrl`
  (`control`), `shift`. Duplicate modifiers in one chord fail validation.
- **Keys:** `a`–`z`, `0`–`9`, `left` (`leftarrow`), `right` (`rightarrow`),
  `up` (`uparrow`), `down` (`downarrow`), `return` (`enter`), `tab`, `space`,
  `escape` (`esc`), `backspace` (`delete`), `-` (`minus`), `=` (`equal`), `\`
  (`backslash`), `/` (`slash`), `,` (`comma`), `.` (`period`), `;`
  (`semicolon`), `'` (`quote`), `` ` `` (`backtick`, `grave`), `[`
  (`leftbracket`), `]` (`rightbracket`), and `f1`–`f20`.
- **Modifier requirement:** Every non-function key must include at least one of
  `cmd`, `opt`, or `ctrl` so normal typing cannot be stolen. Function keys
  (`f1`–`f20`) can be bound with or without modifiers.

## Trackpad gestures

When **Window Manager** is on and `[bindings]` includes at least one gesture,
SweetMX listens for 4-finger swipes and 4- or 5-finger pinches (pinching on a
trackpad commonly places the thumb plus four fingers). One-, two-, and
three-finger contacts are ignored completely so pointer motion, 2-finger scroll
and zoom, and 3-finger drag stay untouched.

- **One command per placement:** A gesture fires at most once per hand
  placement and resets only after every finger lifts off the trackpad.
- **Isolated touch fallback:** Only
  [Sources/WMPlatform/Touch.swift](../Sources/WMPlatform/Touch.swift) loads
  private trackpad symbols (`MultitouchSupport`). If unavailable, gestures stay
  disabled while keyboard shortcuts remain active.
- **Natural direction defaults:** `swipe-left-4` -> `grid right`,
  `swipe-right-4` -> `grid left`, `swipe-up-4` -> `grid down`, `swipe-down-4`
  -> `grid up`, `pinch-out-4` -> `zoom in`, and `pinch-in-4` -> `zoom out`.
- **Allowed gesture names:** [Sources/WMCore/Gesture.swift](../Sources/WMCore/Gesture.swift)
  permits `swipe-left-4`, `swipe-right-4`, `swipe-up-4`, `swipe-down-4`,
  `pinch-in-4`, and `pinch-out-4` (ASCII case-insensitive, including
  space-separated spellings such as `"swipe left 4"`). Unknown gesture names,
  modifier + gesture chords, and duplicate gesture bindings fail with line
  numbers while keeping active bindings intact.
- **Conflicting macOS system gestures:** When you first turn on **Window
  Manager** with gesture bindings active, SweetMX reads macOS Trackpad and
  Dock preferences read-only and shows a non-blocking notice (and menu item
  while conflicts remain) listing which options under **System Settings →
  Trackpad → More Gestures** to disable or move to 3 fingers: **Swipe between
  full-screen applications**, **Mission Control**, **App Exposé**,
  **Launchpad**, and **Show Desktop**.

## Commands

| Command | Effect |
| --- | --- |
| `focus left\|right\|up\|down` | Focus the neighboring window in that direction |
| `focus display left\|right\|up\|down\|next\|prev` | Focus another connected display spatially or cyclically |
| `move left\|right\|up\|down` | Move the focused window one step in the tree |
| `move display left\|right\|up\|down\|next\|prev` | Move the focused window to another connected display |
| `split horizontal\|vertical` | Put the focused window in a new split on that axis |
| `resize left\|right\|up\|down <n>` | Grow or shrink the focused window by a fraction of its split |
| `zoom in` / `zoom out` | Zoom one level into or out of the workspace tree |
| `grid left\|right\|up\|down` | Move all displays to the adjacent cell on the 2D workspace grid |
| `goto <name>` or `goto <x> <y>` | Jump all displays to a named workspace or grid coordinate |
| `send <name>` or `send <x> <y>` | Send the focused window to a workspace on the same display |
| `reload config` | Reload `window-manager.toml` atomically |

## Default bindings

| Action | Default shortcut |
| --- | --- |
| Move across the grid | `Ctrl+Opt+H`, `J`, `K`, `L` |
| Zoom in / zoom out | `Ctrl+Opt+=`, `Ctrl+Opt+-` |
| Focus a window | `Ctrl+Opt+Left`, `Right`, `Up`, `Down` |
| Focus next / previous display | `Ctrl+Opt+]`, `Ctrl+Opt+[` |
| Move window to next / previous display | `Ctrl+Opt+Shift+]`, `Ctrl+Opt+Shift+[` |
| Move a window | `Ctrl+Opt+Shift+H`, `J`, `K`, `L` |
| Split horizontal / vertical | `Ctrl+Opt+\`, `Ctrl+Opt+Return` |
| Jump to workspace `1`–`10` | `Cmd+1`–`Cmd+9`, `Cmd+0` |
| Send window to workspace `1`–`10` | `Cmd+Opt+1`–`Cmd+Opt+9`, `Cmd+Opt+0` |
| Jump to letter workspace | `Opt+A, B, D, G, I, M, O, P, R, S, U, V, W, X, Y, Z` |
| Send window to letter workspace | `Opt+Shift+<letter>` for the same 16 letters |
| Reload configuration | `Ctrl+Opt+R` |
| Trackpad grid moves (natural) | `swipe-left-4` (`grid right`), `swipe-right-4` (`grid left`), `swipe-up-4` (`grid down`), `swipe-down-4` (`grid up`) |
| Trackpad zoom (natural) | `pinch-out-4` (`zoom in`), `pinch-in-4` (`zoom out`) |

### Keyboard layout notes

- **Turkish-QWERTY-PC:** `Option+E` (`€`), `Option+N` (`~`), `Option+Q`
  (`@`), and `Option+T` (`₺`) type daily symbols, and `H`/`J`/`K`/`L` act as
  directional controls. Default letter workspaces skip `C`, `E`, `F`, `H`, `J`,
  `K`, `L`, `N`, `Q`, and `T` so typing stays unaffected. You can still bind any
  letter `A`–`Z` in your own `window-manager.toml`.
- **Conflict-free numbered sends:** Built-in `send 1`–`10` bindings use
  `Cmd+Opt+1`–`0` so macOS Screenshot shortcuts (`Cmd+Shift+3/4/5`) stay free.

## Shortcut conflict rules

One shared shortcut ownership rule spans App Search, Clipboard History, Quick
Scratchpad, and the Window Manager:

- Any window manager binding that matches the active App Search shortcut
  (default `Cmd+Space`), Clipboard History shortcut (default `Opt+Space`), or
  Quick Scratchpad shortcut (default `Opt+Cmd+.`) fails validation with its line
  number and the owning feature's name.
- Choosing a launcher shortcut preset that is currently bound by the window
  manager fails while keeping the existing launcher shortcut active.
- Duplicate key chords or gestures inside `[bindings]`, including normalized
  modifier aliases (`"ctrl+opt+h"` and `"Option+Control+H"`) or space-separated
  gesture spellings, fail naming both line numbers.

## Migrating from AeroSpace and Spaceman

1. Quit **AeroSpace** and **Spaceman** and disable their login items.
2. Copy
   [Resources/window-manager.example.toml](../Resources/window-manager.example.toml)
   to `~/Library/Application Support/SweetMX/window-manager.toml` if you want
   custom gaps, workspaces, bindings, or `[[rules]]`.
3. In **System Settings → Keyboard → Keyboard Shortcuts**, disable any macOS
   **Switch to Desktop** bindings that clash with your workspace shortcuts.
4. Turn on **Window Manager** in the SweetMX menu bar menu and grant
   Accessibility permission if prompted.

---

See [SECURITY.md](../SECURITY.md#window-manager-security-model) for the window
manager security model (hotkeys, `Touch.swift` isolation, config checks,
`PrivateFileStore` state, and `#if DEBUG` control socket).
