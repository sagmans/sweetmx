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
- **Safe restore:** Turning the window manager off, quitting SweetMX, `SIGTERM`,
  or crash rescue restores every managed window across all workspaces and zoomed
  views back onto screen.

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
- Bare keys (`[A-Za-z0-9_-]+`), basic strings (`"..."`), and literal strings
  (`'...'`)
- Integers, finite floats, booleans, and single-line scalar arrays (`[x, y]`)
- `#` line comments, `\n` or `\r\n` line endings, and a 256 KiB size limit

Unsupported TOML features (multi-line strings, dotted keys, inline tables,
array tables, `inf`/`nan`, and control characters) fail closed with their line
number.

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
edge (`outer`). Both default to `0` and accept finite numbers from `0` to `1000`.

```toml
[gaps]
inner = 8
outer = 8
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

Maps normalized key combinations to actions. Each key combination binds to at
most one action.

```toml
[bindings]
"ctrl+opt+h" = "grid left"
"ctrl+opt+=" = "zoom in"
"cmd+1" = "goto 1"
"opt+w" = "goto W"
"ctrl+opt+r" = "reload config"
```

Omitting `[bindings]` keeps the built-in bindings. Providing `[bindings]`
replaces the default table completely so you can remove or rebind any default
shortcut (an empty `[bindings]` section unbinds every window manager shortcut).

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

## Commands

| Command | Effect |
| --- | --- |
| `focus left\|right\|up\|down` | Focus the neighboring window in that direction |
| `move left\|right\|up\|down` | Move the focused window one step in the tree |
| `split horizontal\|vertical` | Put the focused window in a new split on that axis |
| `resize left\|right\|up\|down <n>` | Grow or shrink the focused window by a fraction of its split |
| `zoom in` / `zoom out` | Zoom one level into or out of the workspace tree |
| `grid left\|right\|up\|down` | Move to the adjacent cell on the 2D workspace grid |
| `goto <name>` or `goto <x> <y>` | Jump to a named workspace or grid coordinate |
| `send <name>` or `send <x> <y>` | Send the focused window to a workspace or grid coordinate |
| `reload config` | Reload `window-manager.toml` atomically |

## Default bindings

| Action | Default shortcut |
| --- | --- |
| Move across the grid | `Ctrl+Opt+H`, `J`, `K`, `L` |
| Zoom in / zoom out | `Ctrl+Opt+=`, `Ctrl+Opt+-` |
| Focus a window | `Ctrl+Opt+Left`, `Right`, `Up`, `Down` |
| Move a window | `Ctrl+Opt+Shift+H`, `J`, `K`, `L` |
| Split horizontal / vertical | `Ctrl+Opt+\`, `Ctrl+Opt+Return` |
| Jump to workspace `1`–`10` | `Cmd+1`–`Cmd+9`, `Cmd+0` |
| Send window to workspace `1`–`10` | `Cmd+Shift+1`–`Cmd+Shift+9`, `Cmd+Shift+0` |
| Jump to letter workspace | `Opt+A, B, D, G, I, M, O, P, R, S, U, V, W, X, Y, Z` |
| Send window to letter workspace | `Opt+Shift+<letter>` for the same 16 letters |
| Reload configuration | `Ctrl+Opt+R` |

### Keyboard layout and macOS notes

- **Turkish-QWERTY-PC:** `Option+E` (`€`), `Option+N` (`~`), `Option+Q`
  (`@`), and `Option+T` (`₺`) produce symbols used in daily typing, and
  `H`/`J`/`K`/`L` may be used for directional controls. The built-in letter
  defaults skip `E`, `N`, `Q`, `T`, `C`, `F`, `H`, `J`, `K`, and `L` so typing
  is never disrupted, while still allowing every letter `A`–`Z` in your own
  `window-manager.toml`.
- **macOS Screenshot shortcuts:** `Cmd+Shift+3`, `Cmd+Shift+4`, and
  `Cmd+Shift+5` are bound by macOS by default. Disable them in System Settings
  or rebind send-to-workspace shortcuts in `[bindings]` if you use workspaces
  `3`, `4`, or `5`.

## Shortcut conflict rules

SweetMX enforces one shared shortcut ownership rule across App Search,
Clipboard History, and the Window Manager:

- Any window manager binding that matches the active App Search shortcut
  (default `Cmd+Space`) or Clipboard History shortcut (default `Opt+Space`) is
  rejected with its line number and the owning feature's name.
- Choosing a launcher shortcut preset that is currently bound by the window
  manager is likewise refused while leaving the existing launcher shortcut
  active.
- Duplicate key combinations inside `[bindings]`—even when written with
  different modifier order or aliases such as `"ctrl+opt+h"` and
  `"Option+Control+H"`—are rejected naming both line numbers.

## Security model

- **No key event tap:** The window manager registers only the shortcuts in the
  validated binding table using Carbon's `RegisterEventHotKey` under its own
  event signature (`'SWMK'`), separate from `HotkeyManager`. Unbound keystrokes
  never enter SweetMX.
- **Untrusted config handling:** Config files are opened non-blocking, verified
  to be regular files owned by the current user and not world-writable, capped
  at 256 KiB, and parsed strictly.
- **No shell execution or network access:** Config bindings dispatch only
  built-in window manager actions.
