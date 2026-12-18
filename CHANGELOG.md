# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic
Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.3.0] - 2026-12-18

### Added

- Notice-only release update checks (at most daily and on demand from
  **Updates → Check for Updates Now**), with an opt-out menu switch, silent
  single-log failure handling, zero telemetry, and tailored instructions for
  Homebrew (`brew upgrade --cask sweetmx`) and disk-image installs

### Changed

- Hardened release builds to read Developer ID and Team identifiers from
  environment variables or `.env` without shell evaluation
- Expanded and streamlined architecture, Quick Scratchpad, testing, and release
  documentation

## [1.2.5] - 2026-12-16

### Changed

- Modularized the launcher, clipboard history, Quick Scratchpad, settings, and
  tiling window manager internals into acyclic single-responsibility modules
  with strict main-actor clipboard isolation and simplified window-engine
  lifecycle contracts
- Hardened security boundaries by isolating the dynamic multitouch C-ABI loader
  from gesture monitoring and isolating the Quick Scratchpad plain-text
  pasteboard and drag overrides
- Expanded automated characterization coverage across Quick Scratchpad Markdown
  editing, settings persistence, and window-manager focus tracking, and
  consolidated build, release preflight, and coverage-badge scripts

## [1.2.4] - 2026-12-15

### Changed

- Window manager built-in default gaps are now 4 pt inner and 4 pt outer
  (previously 0 pt / 0 pt) so adjacent tiled windows separate cleanly without
  overlapping drop shadows; explicit `inner = 0` / `outer = 0` in
  `window-manager.toml` still opts back into edge-to-edge tiling, and omitting
  either key inherits 4 pt

## [1.2.3] - 2026-12-15

### Fixed

- Unplugging an external Main Display now preserves workspace split trees,
  resize proportions, zoom, and hidden inactive workspaces on the remaining
  Main Display, consolidating workspaces occupied on both displays into
  side-by-side splits
- Reconnecting an external monitor set as Main Display—or switching the Main
  Display in System Settings—restores remembered two-display window ownership
  across reconnects and restarts and moves the Main Display layout onto the
  active Main Display
- Locking macOS or waking displays onto the lock screen now pauses tiling
  immediately without scrambling workspace assignments or overwriting saved
  layouts, and resumes cleanly on unlock
- Visible tiled windows now verify and re-settle out of overlapping positions
  after moves and display transitions, and inactive-workspace windows pulled
  back onto screen by macOS are automatically re-hidden

## [1.2.2] - 2026-12-14

### Fixed

- Closing or minimizing a visible tiled window while another window of the
  same application is hidden on another workspace no longer jumps to that
  workspace or traps keyboard focus off-screen; focus recovers once to a
  remaining visible window on the active workspace without disturbing active
  menus, overlays, popovers, or drags, and empty workspaces stay active
- Explicit cross-workspace switches and activations remain responsive after
  a window closes or minimizes

## [1.2.1] - 2026-12-09

### Fixed

- Window manager commands that act on the focused window (such as
  `Cmd+Opt+<number>` send-to-workspace) now synchronize live visible macOS
  focus first so they always target the window you selected rather than a
  neighboring window in the same workspace
- Passive visible-window focus drift (after background window creation or
  clicking back to a sibling window during a raise grace period) now heals
  automatically, with an Accessibility frontmost fallback when cooperative
  app activation declines

## [1.2.0] - 2026-12-07

### Added

- Floating **Quick Scratchpad** (`Cmd+Opt+.` by default, configurable under
  **Global Shortcuts** and enforced by the shared window manager shortcut
  conflict rules):
  - Single-page macOS 26 Liquid Glass floating non-activating panel with
    remembered screen-relative geometry (`app-settings.json`), active-display
    summoning, narrow-window footer chrome fit, and menu bar entry
  - Zero-dependency live Markdown editor with headings, bold/italic/strike,
    inline code pills, frosted fenced code cards (collapsing inactive fences
    with subtle language pills), continuous blockquote bars, lists with optical
    checkbox alignment, wrapped hanging indents, smart continuation, and
    `Tab`/`Shift+Tab` indentation, strict `http(s)` clickable links,
    active-line syntax reveal, clickable `- [ ]` / `- [x]` checkboxes (`[]` +
    Space, `- [ ]`, `Cmd+Return`, or click) with native Undo, high-contrast
    purple Markdown styling, and indentation-safe **Clear Done**
  - Direct Clipboard History text paste handoff while Quick Scratchpad is key
    (copy-only fallback for images and read-only states without posting
    `Cmd+V` to background apps) and `org.nspasteboard.source` bundle
    attribution on copy and cut
  - Hardened fail-closed plain UTF-8 persistence at
    `~/Library/Application Support/SweetMX/scratchpad.md` (`0700`/`0600`,
    `512 KiB` cap, coalesced autosave, and synchronous hide/sleep/exit flush)
- App uninstall from app search with `Cmd+U` and the row context menu
  **Uninstall…** (on by default; opt out via `Uninstall.enabled = false`):
  - Confirmation sheet with **App only** / **App and all related files**
    (`Cmd+A`), `Cmd+Return` confirmation, and Trash-only removal (no permanent
    deletion)
  - Strict allowlisted `~/Library` scan with code-signature identity checks,
    second-copy detection, locked sandbox containers, Homebrew cask and vendor
    uninstaller notices, and blocks for system extensions and security software
  - Polite quit wait without force-quit, plus Finder administrator hand-off via
    a structured Apple Event after pre-Finder symlink and identity re-checks
- Tiling window manager (off by default under **Window Manager** in the SweetMX
  menu, no SIP changes required):
  - Pure `WMCore` tiling tree and infinite 2D virtual workspace grid with
    unlimited zoom depth, minimum-size preservation, and offline scenario/fuzz
    verification (`wm-sim`)
  - Off-main-actor Accessibility window engine (`WMPlatform`) with per-call
    timeouts, automatic floating of dialogs/sheets/fixed-size windows,
    immediate cleanup of closed retained windows (for example Tailscale) and
    re-tiling of reopened windows reusing the same `CGWindowID`, and guaranteed
    restore on stop, quit, signals, or crash
  - Zero-dependency TOML configuration at
    `~/Library/Application Support/SweetMX/window-manager.toml` with Carbon
    `RegisterEventHotKey` shortcuts (no key event tap), trackpad multi-finger
    gesture recognition and bindings, atomic live reload (`Ctrl+Opt+R`), shared
    launcher shortcut conflict detection, and built-in `Cmd+1`–`Cmd+0` and
    `Opt+<letter>` workspace defaults
  - Live menu bar workspace and zoom indicator (`1`, `W`, `1 z2`), focus follow
    across workspaces, external app/link cross-workspace activation switching,
    App Search jump-to-workspace for running apps, and zoom-safe Clipboard
    History paste
  - Daily-use safety: synchronized multi-display workspaces with per-display
    tiling trees and display focus/move shortcuts, display connect, disconnect,
    and resolution handling, sleep/wake layout preservation, declarative
    per-app `[[rules]]` (`float` and `workspace`, with active-workspace
    affinity for new windows of pinned apps), native macOS full-screen leave
    and return-to-slot, next-launch crash rescue (`wm-rescue.json`) across all
    workspaces even after `SIGKILL`, and versioned layout session persistence
    and deterministic replay (`wm-session.json`) across restarts, reinstalls,
    upgrades, crashes, and reboots
- Durable app-level settings persistence
  (`~/Library/Application Support/SweetMX/app-settings.json`, `0700`/`0600`,
  bidirectional `UserDefaults` reconciliation, and Launch at Login replay on
  bundle relocation) plus unconditional `SIGTERM`/`SIGINT`/`SIGHUP` flushing
  for layouts, Quick Scratchpad, settings, clipboard history, and recent apps
  even when tiling is off
- Homebrew install from the tap `sagmans/tap`:
  `brew install --cask sagmans/tap/sweetmx`. Each release publishes its cask
  to the tap

### Changed

- A manual release sends each artifact to Apple one time. `make dist` and
  `make release` use an app that is notarized and packages that are built,
  and work again only when the sources or resources changed
- The release steps read Apple's notarization answer as JSON, so a release
  needs `jq`
- The release disk image is built with `diskutil image`, the replacement for
  the deprecated `hdiutil create`

### Fixed

- `make preflight` stops when the tag of the version exists, here or on
  `origin`, or a release tool is missing
- The release folder holds only complete packages. The archives are built in
  a work folder, and Apple's answers are kept in a different folder
- A rejected notarization removes the packages of the earlier build
- `make release` and `make ship` stop at the start when the release notes
  are missing, not after the tag is pushed

## [1.1.2] - 2026-11-25

### Added

- Install steps in the README for the release download
- MIT license
- Contributing guide and security policy with a private reporting path
- GitHub issue templates (bug report, feature request, docs improvement, chore)

### Changed

- Renamed AppleBox to SweetMX, with the new bundle ID `com.sagmans.sweetmx`.
  The first launch copies clip history, recent apps, and shortcut choices
  from AppleBox, or from Bitekey, the name of unreleased builds in between.
  Each kind of data comes from the newest old app that left it. Old data is
  not changed. macOS asks again for the paste permission.
- Replaced the apple-shaped logo with a candy (bonbon) icon on the launcher's
  violet. The app ships a native glass icon, so `make bundle` and
  `make install` need full Xcode, not only the Command Line Tools
- CI installs exact, checksum-verified SwiftFormat 0.63.1 and SwiftLint 0.65.1
  instead of the latest Homebrew release, so style checks no longer drift
- `make format` and `make format-check` (and so the pre-commit hook) require
  SwiftFormat 0.64.1 exactly, because the local hooks replaced CI and used
  whatever SwiftFormat release was installed
- `make lint` (and so the pre-commit hook) requires SwiftLint 0.65.1 exactly,
  for the same reason

### Removed

- README static coverage badge and the old story checklist, which no longer
  matched the project

### Fixed

- The release disk image is signed, so Gatekeeper accepts the image and not
  only the app in it. A failed notarization of the image stops the release
- README GitHub Actions tests badge link
- Info.plist bundle version fields now correctly set to 1.1.2
- Clipboard accessibility label test no longer races the 0.5 s clipboard monitor
  timer
- All clipboard tests poll the pasteboard directly instead of waiting a fixed
  0.6 s for the monitor timer, so they no longer flake on loaded runners

## [1.1.1] - 2026-01-17

### Added

- Code signing and notarization support in build system

### Changed

- Improved clean target to remove additional build artifacts

### Fixed

- Deterministic persistence flush and atomic writes for clipboard data
- Thread-safety in MockFileSystem for tests

## [1.1.0] - 2026-01-15

### Added

- Packaging and release automation via Makefile
- Release guide documentation

### Changed

- Updated platform requirements for macOS 26

## [1.0.0] - 2026-01-15

### Added

- Alternative hotkey shortcuts (Cmd+F1 and Cmd+F2)
- Fuzzy match highlighting in clipboard sidecar
- Exact substring match prioritization in fuzzy matcher
- Recent apps display with instant search
- Premium panel system for header/results/sidecar
- Clipboard sidecar preview panel with visibility rules
- macOS accessibility settings support in styling
- Makefile and Info.plist for macOS build

### Changed

- Search updates on each keystroke for instant feedback
- Faster fuzzy matching algorithm
- Cached indices for fast startup
- Refined glass styling for UI
- Polished results list with card rows and refined selection
- Upgraded search header bar styling and focus treatment
- Aligned sidecar preview styling with lower contrast

### Fixed

- Single-line display enforcement for clipboard list items
- Esc key now clears and closes search properly
- Carbon global hotkeys implementation
- Centered search text and selection highlight
