# Window Manager

SweetMX includes a tiling window manager that sits beside app search and
clipboard history. It is off by default; turn it on from the SweetMX menu bar
menu.

## Menu bar indicator, focus follow, and launcher integration

When **Window Manager** is turned on:

- **Menu bar indicator:** SweetMX shows the active workspace directly beside its
  menu bar icon—its configured name (`1`–`10`, `W`, …) or `(x,y)` for unnamed
  grid cells—and appends `z<depth>` when zoomed (`1 z2`, `(0,-1) z1`). Turning
  the window manager off restores the icon-only menu bar item.
- **Dropdown status:** The SweetMX menu displays the full status line, such as
  `Workspace: 1 (0,0)` or `Workspace: 1 (0,0) z2`.
- **Follow the focus:** Activating a managed window on another workspace (via
  `Cmd+Tab`, the Dock, or an app activation) switches SweetMX to that workspace.
- **App Search & Clipboard History:** Picking an already-running app in App
  Search switches directly to the workspace holding its managed window; newly
  launched apps join the current workspace. Pasting a clip from Clipboard
  History while zoomed lands in the zoomed window without disturbing zoom state
  or revealing hidden siblings.
- **Safe restore & crash rescue:** Turning the window manager off, quitting
  SweetMX, `SIGTERM`, fault signals, or next-launch crash rescue restores every
  managed window across all workspaces and zoomed views back onto a connected
  visible display. Even after `SIGKILL`, the next launch of SweetMX restores
  hidden windows from `wm-rescue.json` before tiling starts when tiling is off
  (or replays directly into the saved layout without flashing hidden windows
  onto Workspace 1 when tiling starts on), clamping frames from disconnected
  monitors onto a connected display and removing the rescue file once every
  window returns.
- **Session persistence & replay:** SweetMX continuously saves your workspace
  grid, per-display split trees and resize weights, zoom state, active
  workspace, focus, disconnected-display evacuations, and native full-screen
  slots to `~/Library/Application Support/SweetMX/wm-session.json` and replays
  them automatically on the next launch—across normal quit/relaunch,
  `make install` dev reinstalls, Homebrew/DMG upgrades, `SIGKILL` restarts, and
  macOS reboots:
  - **Same-boot matching:** Matches live windows by verified `(windowID,
    processID)` and bundle compatibility so every window returns to its exact
    split, workspace, display, and zoom state without flashing onto Workspace 1.
  - **Restarted-app and cross-reboot fallback:** When an app restarts or macOS
    reboots, matches windows deterministically by `(bundleIdentifier, ordinal)`
    (never storing window titles or document paths). Any unmatched new window
    falls back to `[[rules]]` or the restored active workspace.
  - **Crash-recovery fidelity:** While tiling is active, `wm-session.json`
    preserves true pre-tiling frames alongside `wm-rescue.json`, so relaunching
    with tiling on after `SIGKILL` replays your layout and later turning tiling
    off still returns every window to its original pre-tiling frame. If
    Accessibility permission is missing or no display is connected at launch,
    SweetMX leaves `wm-session.json` untouched until tiling can start cleanly.
  - **Durable app settings & exit flushing:** All non-TOML feature settings
    (launcher and Quick Scratchpad shortcuts, Quick Scratchpad panel geometry,
    clipboard capture pause, App Uninstall toggle, Window Manager toggle,
    gesture guidance state, and Launch at Login bundle-move intent) mirror
    atomically to `~/Library/Application Support/SweetMX/app-settings.json`
    while staying compatible with `defaults write` / `defaults delete <key>`
    and launch arguments. `SIGTERM`, `SIGINT`, and `SIGHUP` flush window
    layouts, Quick Scratchpad, app settings, clipboard history, and recent apps
    unconditionally even when the window manager is off.

## Multi-display, sleep/wake, and native full screen

- **Synced workspaces across displays:** All connected displays share one active
  workspace coordinate on the 2D grid simultaneously. Inside each workspace,
  every connected monitor keeps its own independent tiling tree (`root`,
  `viewRoot`, `focus`). Switching workspaces (`goto`, `grid`) switches every
  connected display together while keeping each window pinned to its own
  monitor. The menu bar indicator shows the active workspace and the focused
  display's zoom depth.
- **Display focus, keyboard moves, and mouse drag:** Use `focus display`
  (`left|right|up|down|next|prev`) to switch focus between connected displays
  and `move display` (`left|right|up|down|next|prev`) to move the focused window
  onto another display (focus follows the moved window). Dragging a tiled window
  onto another monitor with the mouse reassigns it to that display's tree in the
  current workspace instead of snapping it back. Sending a window to another
  workspace (`send`) preserves its display assignment inside the target
  workspace, and newly discovered windows stay on the display containing their
  frame.
- **Display connect, disconnect, Main Display switches, and resize:** Resolution
  or work-area changes re-tile visible windows cleanly. Unplugging a Main
  Display preserves every workspace, split tree, resize weight, and zoom state
  on the remaining Main Display (consolidating dual-display workspaces into
  side-by-side splits without flattening internal trees), keeps inactive
  workspaces hidden via post-transition verification and hidden-escape healing,
  and clamps restored frames into connected screen bounds. Plugging in an
  external monitor designated as Main Display (same or different monitor) moves
  the Main layout onto it while restoring secondary-display windows to the
  built-in display (persisted across restarts in `wm-session.json`); switching
  the Main Display in **System Settings → Displays** moves/swaps the Main layout
  onto the new Main Display too.
- **Sleep, lock screen, and wake:** SweetMX pauses Accessibility churn on system
  sleep (`willSleep`), display sleep (`screensDidSleep`), screen lock
  (`com.apple.screenIsLocked` / `CGSSessionScreenIsLocked`), and Fast User
  Switching (`sessionDidResignActive`), flushes the crash-rescue and session
  snapshots, stays paused if displays wake onto the lock screen, and reconciles
  displays, frames, and hidden workspaces cleanly after unlock.
- **Native macOS full screen:** When a tiled window enters native macOS full
  screen (`AXFullScreen`), it leaves the tiling tree immediately so its siblings
  expand cleanly and SweetMX never fights the full-screen Space. When it exits
  native full screen, SweetMX returns it to its original workspace, display, and
  tree slot (falling back to the primary display if that monitor disconnected).

## Configuration file

SweetMX reads its window manager configuration from:

```text
~/Library/Application Support/SweetMX/window-manager.toml
```

A complete annotated starting point ships in
[Resources/window-manager.example.toml](../Resources/window-manager.example.toml).
When no config file exists, SweetMX runs with the built-in defaults that match
that example file.

### Reloading

Press `Ctrl+Opt+R` (or choose **Reload Window Manager Config** from the menu)
to reload `window-manager.toml` without restarting SweetMX.

Reloads are atomic:

- SweetMX validates the entire file and registers any new shortcuts before
  removing old ones.
- If the file contains a syntax, key, command, workspace, duplicate, or
  shortcut-conflict error, SweetMX reports one error with its line number and
  keeps every previously active shortcut running unchanged.
- Turning **Window Manager** off unregisters every window manager shortcut
  immediately so keys pass directly to applications again.

## Format and TOML parser choice

`window-manager.toml` uses a strict subset of TOML 1.0:

- Single-segment `[section]` headers (`[gaps]`, `[workspaces]`, `[bindings]`)
  and single-segment `[[rules]]` array tables
- Bare keys (`[A-Za-z0-9_-]+`), basic strings (`"..."`), and literal strings
  (`'...'`)
- Integers, finite floats, booleans, and single-line scalar arrays (`[x, y]`)
- `#` line comments, `\n` or `\r\n` line endings, and a 256 KiB size limit

Unsupported TOML features (multi-line strings, dotted keys, inline tables,
unknown array tables, `inf`/`nan`, and control characters) fail closed with
their line number.

### Parser vetting decision

Three Swift TOML packages were vetted before building the loader:

| Package | Version / Age | License | Result |
| --- | --- | --- | --- |
| `dduan/TOMLDecoder` | `0.4.5` (Jul 2026) | MIT | Rejected: drops per-entry source line numbers after parsing and reports only one line on duplicate keys. |
| `mattt/swift-toml` | `2.3.1` (Nov 2026) | MIT | Rejected: wraps C++ `toml++` (binary-size and memory-safety surface), latest tag is under minimum release age, and drops per-entry line numbers. |
| `LebJe/TOMLKit` | `0.6.0` (Jan 2024) | MIT | Rejected: unmaintained for nearly two years, wraps C++ `toml++`, and drops per-entry line numbers. |

Because acceptance requires exact source line numbers for semantic errors
(unknown commands, unknown keys, shortcut conflicts) and **both** line numbers
for duplicate bindings (including equivalent modifier spellings), `WMCore`
implements a small, zero-dependency, fuzz-tested TOML subset reader directly in
Swift.

## Sections

### `[gaps]`

Optional spacing in points between tiled windows (`inner`) and around the screen
edge (`outer`). Both default to `4` (a thin framed separation) and accept finite
numbers from `0` to `1000` (set `0` to tile edge to edge).

```toml
[gaps]
inner = 4
outer = 4
```

### `[workspaces]`

Maps workspace names to unique `[x, y]` cells on the infinite 2D grid. Names use
1 to 32 ASCII characters from `[A-Za-z0-9_-]`, and coordinates stay within
`-10000...10000`. Each cell may have at most one name so the menu can display
the current workspace unambiguously.

```toml
[workspaces]
"1" = [0, 0]
"2" = [1, 0]
W = [0, 1]
```

Omitting `[workspaces]` keeps the built-in map (`1`–`10` on row `0`, and 16
letter workspaces on row `1`).

### `[bindings]`

Maps normalized key combinations and trackpad gestures to actions. Each key
combination or gesture binds to at most one action.

```toml
[bindings]
"ctrl+opt+h" = "grid left"
"ctrl+opt+=" = "zoom in"
"cmd+1" = "goto 1"
"opt+w" = "goto W"
"ctrl+opt+r" = "reload config"
"swipe-left-4" = "grid right"
"pinch-out-4" = "zoom in"
```

Omitting `[bindings]` keeps the built-in keyboard and trackpad bindings.
Providing `[bindings]` replaces the default table completely so you can
override or unbind any default shortcut or gesture (an empty `[bindings]`
section unbinds every window manager shortcut and gesture).

### `[[rules]]`

Optional declarative per-app rules matched strictly by macOS bundle identifier
(`app_id`). Each `[[rules]]` entry must specify `app_id` (reverse-DNS ASCII
identifier with at least two dot-separated segments, no wildcards) and either
`float = true` or `workspace = "<name>"` (validated against `[workspaces]`):

```toml
[[rules]]
app_id = "com.apple.systempreferences"
float = true

[[rules]]
app_id = "com.mitchellh.ghostty"
workspace = "1"

[[rules]]
app_id = "com.apple.Safari"
workspace = "W"
```

Validation rules:

- Each `app_id` may appear at most once (matched ASCII case-insensitively);
  duplicates fail naming both line numbers.
- Combining `float = true` and `workspace` in one rule, omitting both, naming an
  unknown workspace, or using unknown keys fails closed with the line number.
- `float = true` takes effect immediately on startup and on live config reload;
  `workspace` evaluates workspace-first: if the active workspace already holds a
  managed window of that app (across any connected display, zoomed view, or
  native full-screen slot, excluding floating windows), newly discovered windows
  stay in the active workspace and tile beside focus; otherwise they route to
  the named workspace without overriding windows you later move manually with
  `send`.

## Allowed key names and modifiers

Keys come from a fixed allowlist in `Sources/WMCore/KeyNames.swift`. Any name
outside the table—including raw virtual key codes—is rejected with its line
number. Names are matched case-insensitively using ASCII folding.

- **Modifiers:** `cmd` (`command`), `opt` (`option`, `alt`), `ctrl`
  (`control`), `shift`. Duplicate modifiers in one combination are rejected.
- **Keys:** `a`–`z`, `0`–`9`, `left`, `right`, `up`, `down`, `return`
  (`enter`), `tab`, `space`, `escape` (`esc`), `backspace` (`delete`), `minus`
  (`-`), `equal` (`=`), `backslash` (`\`), `slash` (`/`), `comma` (`,`),
  `period` (`.`), `semicolon` (`;`), `quote` (`'`), `backtick` (`` ` ``,
  `grave`), `[` (`leftbracket`), `]` (`rightbracket`), and `f1`–`f20`.
- **Modifier requirement:** Every non-function key must include at least one of
  `cmd`, `opt`, or `ctrl` so normal typing cannot be stolen accidentally.
  Function keys (`f1`–`f20`) may be bound with or without modifiers.

## Trackpad gestures

When **Window Manager** is turned on and at least one trackpad gesture is bound
in `[bindings]`, SweetMX listens for 4-finger swipes and 4- or 5-finger pinches
(human pinches on MacBook trackpads naturally place the thumb plus four
fingers). One-, two-, and three-finger contacts are ignored completely so normal
pointer movement, 2-finger scrolling, 2-finger pinch-to-zoom in Safari and
Preview, and 3-finger dragging stay untouched.

- **One command per placement:** A gesture fires at most once per hand
  placement and resets only after every finger lifts off the trackpad.
- **Natural direction defaults:** 4-finger swipes move the workspace sheet with
  your fingers on both axes (`swipe-left-4` -> `grid right`, `swipe-right-4` ->
  `grid left`, `swipe-up-4` -> `grid down`, `swipe-down-4` -> `grid up`), and
  4/5-finger pinches match macOS pinch zoom (`pinch-out-4` -> `zoom in`,
  `pinch-in-4` -> `zoom out`). Override or omit any entry in `[bindings]` to
  customize or disable it.
- **Allowed gesture names:** Gestures come from a fixed allowlist in
  `Sources/WMCore/Gesture.swift`: `swipe-left-4`, `swipe-right-4`,
  `swipe-up-4`, `swipe-down-4`, `pinch-in-4`, and `pinch-out-4` (case-
  insensitive ASCII, plus space-separated spellings such as `"swipe left 4"`).
  Any unknown gesture name, modifier + gesture chord, or duplicate gesture
  binding is rejected with its line number while keeping the previous running
  config active.
- **Conflicting macOS system gestures:** When you first enable **Window
  Manager** with trackpad gestures active, SweetMX inspects your macOS Trackpad
  and Dock gesture preferences read-only and shows a one-time non-blocking
  notice (and a menu shortcut while conflicts remain) listing which options
  under **System Settings → Trackpad → More Gestures** to turn off or move to
  3 fingers: **Swipe between full-screen applications**, **Mission Control**,
  **App Exposé**, **Launchpad**, and **Show Desktop**.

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

### Keyboard layout and macOS notes

- **Turkish-QWERTY-PC:** `Option+E` (`€`), `Option+N` (`~`), `Option+Q`
  (`@`), and `Option+T` (`₺`) produce symbols used in daily typing, and
  `H`/`J`/`K`/`L` may be used for directional controls. The built-in letter
  defaults skip `E`, `N`, `Q`, `T`, `C`, `F`, `H`, `J`, `K`, and `L` so typing
  is never disrupted, while still allowing every letter `A`–`Z` in your own
  `window-manager.toml`.
- **Conflict-free numbered send defaults:** Built-in `send 1`–`10` bindings use
  `Cmd+Opt+1`–`0` so macOS Screenshot shortcuts (`Cmd+Shift+3/4/5`) continue to
  work unmodified.

## Shortcut conflict rules

SweetMX enforces one shared shortcut ownership rule across App Search,
Clipboard History, Quick Scratchpad, and the Window Manager:

- Any window manager binding that matches the active App Search shortcut
  (default `Cmd+Space`), Clipboard History shortcut (default `Opt+Space`), or
  Quick Scratchpad shortcut (default `Opt+Cmd+.`) is rejected with its line
  number and the owning feature's name.
- Choosing a launcher shortcut preset that is currently bound by the window
  manager is likewise refused while leaving the existing launcher shortcut
  active.
- Duplicate key combinations inside `[bindings]`—even when written with
  different modifier order or aliases such as `"ctrl+opt+h"` and
  `"Option+Control+H"`—are rejected naming both line numbers.

## Migrating from AeroSpace and Spaceman

1. Quit **AeroSpace** and **Spaceman** and turn off their login items so only
   SweetMX moves windows and owns your workspace shortcuts.
2. Copy
   [Resources/window-manager.example.toml](../Resources/window-manager.example.toml)
   to `~/Library/Application Support/SweetMX/window-manager.toml` if you want
   custom gaps, workspace coordinates, shortcuts, or `[[rules]]` (equivalent to
   AeroSpace's `on-window-detected` float/workspace rules).
3. In **System Settings → Keyboard → Keyboard Shortcuts**, disable any macOS
   **Switch to Desktop** bindings that clash with your chosen workspace
   shortcuts.
4. Turn on **Window Manager** from the SweetMX menu bar icon and grant the
   Accessibility permission if prompted. SweetMX replaces Spaceman's indicator
   directly beside its menu bar icon and restores every window cleanly whenever
   you turn tiling off.

## Security model

- **No key event tap:** The window manager registers only the shortcuts in the
  validated binding table using Carbon's `RegisterEventHotKey` under its own
  event signature (`'SWMK'`), separate from `HotkeyManager`. Unbound keystrokes
  never enter SweetMX.
- **Isolated private touch loader:** Only `Sources/WMPlatform/Touch.swift` loads
  `MultitouchSupport.framework` dynamically via `dlopen`/`dlsym` (never linked
  in `Package.swift`); memory-safe lifecycle and gesture dispatch sit separately
  in `Sources/WMPlatform/TouchMonitor.swift`. If the framework or any required
  symbol is unavailable on a future macOS release, gestures turn off cleanly,
  SweetMX logs one warning, and all keyboard shortcuts keep working unaffected.
  System trackpad preferences are read-only and never mutated by SweetMX.
- **Untrusted config handling:** Config files are opened non-blocking, verified
  to be regular files owned by the current user and not world-writable, capped
  at 256 KiB, and parsed strictly.
- **No shell execution or network access:** Config bindings and `[[rules]]`
  dispatch only built-in window manager actions.
- **Hardened crash rescue, session, and settings storage:** `wm-rescue.json`,
  `wm-session.json`, and `app-settings.json` all share a hardened POSIX store
  inside a `0700` user-owned folder with `0600` file permissions, written
  atomically with `O_NOFOLLOW` and `st_nlink == 1` checks, read non-blocking
  under strict byte caps, and failed closed if a symlink, hardlink, wrong
  owner, or unsafe permission is detected. Neither `wm-session.json` nor
  `app-settings.json` stores window titles, document paths, clipboard content,
  or personal data; `wm-rescue.json` is cross-checked against WindowServer PIDs
  on startup and deleted once every window is restored.
