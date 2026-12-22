# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic
Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.4.2] - 2026-12-22

### Security

- Hardened recent application history (`recent_applications.json`) reads and
  writes through `PrivateFileStore` (`0700` directory, `0600` owner-only file,
  symlink/hardlink rejection, non-blocking regular-file checks, `64 KiB` /
  `50`-entry bounds, and fail-closed unsafe path lockout), preserving corrupt
  files across passive startup while healing on explicit launches
- Tightened shared local path validation across search persistence stores to
  reject control/bidi scalars and canonical NFC-to-NFD expansion past
  `PATH_MAX - 1`

## [1.4.1] - 2026-12-22

### Fixed

- Opening App Search on a fresh start now loads visible and recent app icons
  (and their colored glows) promptly and updates them live in place instead of
  leaving rows stuck on placeholder squares until reopening, without causing
  off-screen redraw storms
- Floating overlays (launcher, Quick Scratchpad, and World Clock) no longer
  display sharp rectangular shadow outlines, stepped top corner lines, or
  tinted corner spandrels around rounded glass edges on macOS 26 and 27

## [1.4.0] - 2026-12-22

### Added

- World Clock floating map panel with offline world map, live solar day/night
  terminator, customizable city pins, global shortcut, and menu bar integration
- Frequency-weighted App Search ranking backed by local pick history and an App
  Ranking inspector
- Deferred startup session preservation in the window manager so live same-boot
  windows unreachable during initial Accessibility discovery (native Full-Screen
  Spaces, other Spaces, hidden apps, or momentarily stalled apps) remain
  preserved in `wm-session.json` across restarts and restore cleanly on arrival

### Changed

- Modularized floating panel, shell chrome, World Clock, and App Search
  internals and hardened local comment-freshness, type-check, and security hook
  checks

### Fixed

- App Search now discovers newly installed, nested, and Cryptex-hosted app
  bundles (including dotted executable names) without stale cache poisoning,
  prefers real bundles over aliases, and deduplicates canonical paths
- Window manager resolves the frontmost app cleanly when `AXFocusedUIElement` is
  absent (such as Chromium and Electron apps)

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

- **Liquid Glass launcher panel:**
  - Non-activating SwiftUI panel that opens on the screen under the pointer
    without stealing focus from the frontmost app, uniting search, results,
    inline clip preview, and macOS-style key-cap hints
  - Violet accent palette, SF Pro type scale, clip-type coloring, and animated
    mode morph, result, preview cross-fade, and feedback transitions (plain
    fades under Reduce Motion)
  - `Recent` / `Applications` and `Today` / `Yesterday` / `Earlier` sections
    with relative copy times
- **Clipboard history controls & attribution:**
  - Copy without automatic paste via `Opt+Return` or the **Copy to Clipboard**
    context-menu action
  - **Pause Capture** / **Resume Capture** toggle that persists across restarts
    while keeping saved clips searchable and replayable
  - Single-clip removal with `Cmd+D` (**Delete Clip… (⌘D)**) and a red-button
    confirmation (`Return` to delete, `Esc` to cancel), plus **Clear History…**
    with confirmation; updates immediately on screen, restores saved entries on
    write failure, and leaves the current system clipboard intact
  - Source app attribution preferring `org.nspasteboard.source` (supporting
    underscores, never crediting SweetMX or preview copies), showing the app
    icon and Finder name in the preview header (read aloud as "Copied from …")
    and forwarding the source on replay
  - Paste permission prompt at launch when missing, with an orange menu bar dot
    and **Relaunch to Enable Paste** (waiting for the prior instance to exit);
    the in-app notice directs users to **Privacy & Security** (documented as
    **Device Control & Data Access** on macOS 27 and **Accessibility** on
    macOS 26)
- **Menu bar, shortcuts & startup:**
  - Menu bar item with the monochrome template logo to open app search or
    clipboard history, switch shortcuts, retry registration, or quit even when
    global shortcuts conflict
  - Independently configurable **Global Shortcuts** presets for app search
    (default `Cmd+Space`) and clipboard history (default `Opt+Space`), adding
    `Cmd+Opt+V` among 12 named presets and keeping the active shortcut if macOS
    rejects a change
  - Opt-in **Launch at Login → Start SweetMX Automatically** menu with **Open
    Login Items Settings** and failure guidance
- **App discovery:**
  - Scanning of `/System/Applications/Utilities` and `/Applications/Utilities`
    (such as Activity Monitor and Disk Utility) and valid nested apps (excluding
    embedded helpers and broken bundles)
  - Finder display names shown and matched alongside installed filenames
- **Project & documentation:**
  - Release-download install steps in the README, including the first-open
    confirmation
  - MIT license, contributing guide (issues open to all; pull requests limited
    to collaborators), security policy with a private reporting path, and
    GitHub issue templates (bug report, feature request, docs improvement,
    chore)
- **Developer tooling:**
  - Release-mode performance benchmark gate (`make benchmark` against
    `benchmarks/baseline.json`) and read-only `make profile-app` inspector
  - Stable local signing via `make local-signing` so macOS retains paste
    permission across rebuilds, with sealed and verified local bundles

### Changed

- **Branding & icon:**
  - Shipped under SweetMX (`com.sagmans.sweetmx`) with a bonbon candy logo on
    the launcher's violet and a native glass icon with dark and tinted variants;
    `make bundle` and `make install` now require full Xcode
- **Storage, limits & privacy:**
  - Moved saved clipboard images into separate owner-only files under
    `clipboard_images` (auto-migrated from inline-Base64 archives and deleted
    on removal, expiry, or orphan cleanup), coalesced saves up to twice per
    second with flush on quit, and dropped image bytes from idle memory;
    downgrading to an earlier version is unsupported because it strips images
    on save
  - Bounded clipboard history to 50 clips for 30 days, skipped text over
    256 KiB and images over 8 MiB under a 32 MiB storage budget (reading up to
    64 MiB from existing archives), enforced owner-only modes on history and
    launch recents, and kept unreadable archives intact
- **Performance & feedback:**
  - Improved search and list rendering with cached clip kinds, folded search
    text, cancellable incremental search, one-pass clip row previews, two-row
    selection redraws, single-row image-load redraws, and cached alphabetical
    app rows
  - Improved clipboard and background efficiency with off-main-thread thumbnail
    and pane-sized preview decoding, per-folder app rescans, debounced recents
    saves, coalesced hourly expiry sweeps, and adaptive clipboard polling
    (500 ms hidden, 200 ms visible)
  - Restyled paste feedback as a short glass-capsule toast with icons and
    VoiceOver announcements (1 s confirmations, 2 s actionable notices)
- **Platform, release & maintainer workflow:**
  - Raised the enforced `Package.swift` deployment target to macOS 26 and
    enabled Swift 6 language mode with default main-actor isolation
  - Unified app and disk image notarization under one timeout with
    stapled-ticket validation and App Store Connect API key guidance (keeping
    signing keys out of the repository)
  - Updated local `make install` and `make run` to stop any already-running
    copy before installing or launching
  - Replaced macOS CI workflows with repo-owned local git hooks (including
    duplication and expanded Swift security checks) and pinned exact tool
    versions: SwiftFormat `0.64.1` and SwiftLint `0.65.1` (after earlier CI
    pins of `0.63.1` and `0.65.1`)

### Removed

- Legacy AppKit launcher window (replaced by the Liquid Glass panel)
- README static coverage badge and the old story checklist, which no longer
  matched the project

### Fixed

- **Launcher panel & focus:**
  - The panel now hides when clicking outside or switching apps, closes and
    cancels open removal prompts when leaving SweetMX, stays unclipped while
    morphing from clipboard to app mode, and closes cleanly if no screen exists
  - Input is ignored while the panel fades out so a repeated `Return` cannot
    paste twice
- **Selection & activation:**
  - Highlighted selection persists across background refreshes, `Return` waits
    for pending searches, cancelled or repeated activations are dropped so clips
    do not paste twice, and double-clicking acts immediately on the clicked
    row
- **Clipboard capture & replay:**
  - Copied clipboard text stays out of logs, and earlier history survives new
    copies arriving during startup loading
  - Saved image clips replay in their original PNG/TIFF format instead of
    pasting their label text
  - Generated, concealed, and transient copies are skipped, replayed clips stay
    out of history, and rapid successive copies capture reliably (including
    while menus are open)
  - Automatic paste targets the originating app and falls back to manual paste
    if focus changes, while skipping paste with a notice if clipboard ownership
    changes; blocked macOS clipboard access is explained while saved clips
    remain available
  - Image previews stay visible under memory pressure, wide and tall thumbnails
    crop cleanly inside their row slot, and capture timers invalidate on the
    main thread
- **App search & keyboard:**
  - Empty app and clipboard searches stay editable, the preview clears when no
    clips match, search stays usable after failed launches (excluding them from
    recents), and the search bar stays anchored when results are empty
  - Apps with identical display names stay distinct, the app index refreshes as
    apps change, and Unicode equivalence and grapheme-cluster match highlights
    render accurately
  - Modified keys pass through to the search field, native editing shortcuts
    (`Cmd+A`, `Cmd+C`, `Cmd+V`, `Cmd+X`, `Cmd+Z`, `Shift+Cmd+Z`) work in search,
    and clip deletion stays off search editing chords
- **Visual polish, VoiceOver & motion:**
  - Match highlights and clip kind badges stay readable on selected rows, the
    `esc` key cap uses text with a spoken "Escape" label, preview character
    counts group digits by locale, and Increase Contrast strengthens edges and
    selection fills
  - VoiceOver announces clip copy times and keeps the `Search Field`,
    `Search Results`, and `Clipboard Preview Panel` labels and hints
  - Feedback motion fires reliably for repeated launch errors, failed deletes,
    and initial toast sizing
- **Build, install, release & docs:**
  - `make install` runs preflight bundle checks before stopping the running
    app, and reopens the prior copy if installation fails
  - The app bundle and DMG volume display the app icon (`CFBundleIconFile` and
    `.VolumeIcon.icns`)
  - The release disk image is signed so Gatekeeper accepts it, failed image
    notarization stops the build, notarization credentials are checked before
    building, and disk images are staged outside the release folder until
    stapled
  - `Info.plist` bundle version fields are set to `1.1.2`, and the README tests
    badge link is fixed
- **Tests:**
  - Clipboard tests (including the accessibility label test) poll the
    pasteboard directly instead of waiting a fixed `0.6 s` for the `0.5 s`
    monitor timer, preventing flakes on loaded runners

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
