# SweetMX - Minimal macOS Launcher and Window Manager

[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

SweetMX is a minimal macOS launcher for app search, clipboard history, a
floating Quick Scratchpad, and tiling window management.

## Install

SweetMX requires macOS 26 or later. Install it with Homebrew or from the
release download; the two give the same signed app.

### Homebrew

```bash
brew install --cask sagmans/tap/sweetmx
```

Then continue at step 3 below. To update, run `brew upgrade --cask sweetmx`.
`brew uninstall --cask sweetmx` removes the app and keeps your clips, recent
apps, scratchpad notes, saved settings, and window manager config and session.
To remove that data too, run `brew uninstall --zap --cask sweetmx`.

### Release download

1. Download the `.dmg` file from the
   [latest release](https://github.com/sagmans/sweetmx/releases/latest).
2. Open the disk image and drag SweetMX to the Applications folder.
3. Open SweetMX from Applications. Its icon shows in the menu bar.
4. Press `Cmd+Space` to search apps, `Opt+Space` to open the clipboard
   history, or `Cmd+Opt+.` to toggle the floating Quick Scratchpad. If
   Spotlight uses `Cmd+Space`, choose a different preset under **Global
   Shortcuts** in the SweetMX menu.
5. Grant the paste permission when macOS asks for it. SweetMX needs it to
   paste a clip into the app in front.

Releases are signed with a Developer ID and notarized by Apple. On the first
open, macOS asks you to confirm an app from the internet; it shows no malware
warning. To update a downloaded copy, download the new release and replace
the app in Applications. Your clips, recent apps, scratchpad notes, saved
settings, and window manager layout stay.

If you used Bitekey or AppleBox, quit it and turn off its login item before
step 3. The first launch of SweetMX copies your data; see
[Moving from Bitekey or AppleBox](#moving-from-bitekey-or-applebox), step 4
onward.

## Building

SweetMX requires macOS 26 or later and Swift 6.2 or later.

```bash
swift build
```

## Running

```bash
swift run
```

## Local Install

`make install` puts a signed development copy at
`~/Applications/SweetMX.app`. Open it from Finder or run
`open ~/Applications/SweetMX.app`.

Run `make local-signing` once first. It creates a self-signed code-signing
identity, "SweetMX Local Development", in your login keychain. Local builds
sign with it, so macOS keeps the paste permission across rebuilds; you grant
it once. Without it, builds are ad-hoc signed and macOS forgets the permission
after each build. The identity is for local builds only: releases are signed
with the Developer ID and notarized (`make ship`).

If you granted the permission to an earlier build with a different signature,
turning the switch off and on is not enough: macOS keeps the old signature. In
System Settings → Privacy & Security, select SweetMX in the paste permission
pane, remove it with **−**, then add `~/Applications/SweetMX.app` with **+**.

Dev and release builds share the bundle ID, saved data, and hotkeys, so run
one at a time. Because their signatures differ, macOS asks for the paste
permission again when you switch between them.

To update, run `make install` again. It checks that the install can go ahead,
then sends a graceful stop signal to any running copy (flushing clips, recent
apps, scratchpad notes, settings, and window layout even when tiling is off),
replaces the bundle atomically, and opens SweetMX again. A refused install
leaves the running copy alone. The installer keeps saved clips, recent apps,
scratchpad notes, settings, and window manager config and layout.
`make uninstall` moves the bundle to Trash and keeps that data.

`make bundle` and `make install` need full Xcode, not only the Command Line
Tools: they compile the app icon with Xcode's asset compiler. If you change
the logo, edit the constants in `scripts/icons/` and run `make icons`. It
regenerates the icon sources, the menu-bar images, `Resources/Logo.png` and
`Resources/AppIcon.icns`. Commit those files with the change.

To opt in to startup, select **Launch at Login → Start SweetMX Automatically**
in the menu bar. Select it again to disable it. If macOS asks for approval,
choose **Open Login Items Settings** from the same submenu. You can also add or
remove the installed app under **System Settings → General → Login Items &
Extensions → Open at Login**. Disable automatic startup before uninstalling.

## Moving from Bitekey or AppleBox

SweetMX was named Bitekey before, and AppleBox before that. Follow these steps
to move. "The old app" is the one you have installed.

1. Quit the old app. Turn off its login item.
2. Run `make local-signing`. It makes the new identity,
   "SweetMX Local Development".
3. Run `make install`. It refuses to run while Bitekey or AppleBox runs.
4. Open SweetMX. The first launch copies clip history, recent apps, and
   shortcut choices. Each kind of data comes from the newest old app that left
   it. Old app data stays unchanged.
5. Grant the paste permission to SweetMX once.
6. Check that your old clips show in the SweetMX clipboard history. Then move
   the old data folder (`~/Library/Application Support/Bitekey` or
   `~/Library/Application Support/AppleBox`) and the old app
   (`~/Applications/Bitekey.app` or `~/Applications/AppleBox.app`) to the
   Trash. If you installed AppleBox from a release download, the old app is
   `/Applications/AppleBox.app`.

If your old clips do not show in step 6, the copy failed. Keep the old app
data. Quit SweetMX, move `~/Library/Application Support/SweetMX` to the Trash,
and open SweetMX again. The next launch tries the copy again. Clips that
SweetMX saved before this step are lost.

## Testing

For a comprehensive testing guide, see **[docs/TESTING.md](docs/TESTING.md)**.

### Quick Start

Run all tests.

```bash
swift test
```

### Code Coverage

Run tests with code coverage and view a report.

```bash
# Run tests with coverage and show per-file report
./scripts/coverage-report.sh

# Show only the summary line
./scripts/coverage-report.sh --summary

# Generate an interactive HTML report (opens in browser)
./scripts/coverage-report.sh --html

# Output raw JSON coverage data
./scripts/coverage-report.sh --json

# Generate shields.io badge JSON (writes coverage-badge.json)
./scripts/coverage-report.sh --badge
```

You can also run coverage manually with Swift.

```bash
# Run tests with coverage enabled
swift test --enable-code-coverage

# View the coverage JSON path
swift test --show-codecov-path

# Generate a text report using llvm-cov
BIN_PATH=$(swift build --show-bin-path)
xcrun llvm-cov report \
  "${BIN_PATH}/SweetMXPackageTests.xctest/Contents/MacOS/SweetMXPackageTests" \
  -instr-profile="${BIN_PATH}/codecov/default.profdata" \
  -ignore-filename-regex='.build|Tests'
```

### Setting Up Git Hooks

Run this once per clone to enable the local checks.

```bash
make hooks   # same as ./scripts/setup-hooks
```

The hooks check commit messages, signatures, sign-off, and secrets. On macOS,
they also run the Swift format and lint checks, dependency audit, static scan,
build, tests, and performance gate. The Makefile pins the required SwiftFormat
and SwiftLint versions.

### Performance

`make benchmark` measures search, indexing, history storage, memory, idle cost
and binary size, and fails when a metric passes its limit in
`benchmarks/baseline.json`. `make profile-app` reads CPU, wakeups, memory and
disk use of the running app. See [docs/PERFORMANCE.md](docs/PERFORMANCE.md).

## Features

- **Global shortcuts** open app search with `Cmd+Space`, clipboard history
  with `Opt+Space`, and Quick Scratchpad with `Cmd+Opt+.` by default. Choose a
  preset for each mode under **Global Shortcuts** in the SweetMX menu. The
  check mark shows the active shortcut. If macOS rejects a choice, SweetMX
  keeps the current shortcut.
- **Quick Scratchpad**: Press `Cmd+Opt+.` (or choose **Quick Scratchpad** from
  the menu bar) to open a single-page floating Liquid Glass Markdown to-do pad
  on the screen under the pointer. Supports live headings, bold (`Cmd+B`),
  italic (`Cmd+I`), inline code (`Cmd+E`), strikethrough (`Cmd+Shift+X`),
  fenced code blocks, blockquotes, lists (`Tab`/`Shift+Tab`), clickable
  `http(s)` links, active-line syntax reveal, clickable `- [ ]` / `- [x]`
  checkboxes (type `[]` + Space or `- [ ]`, `Cmd+Return`, or click) with native
  Undo (`Cmd+Z`), and indentation-safe **Clear Done**. Persisted privately as
  plain UTF-8 Markdown in `~/Library/Application Support/SweetMX/scratchpad.md`
  (`0600`, `512 KiB` cap, fail-closed on unsafe or corrupt files). Pasting text
  from Clipboard History while the scratchpad is focused inserts directly
  without sending synthetic paste events to background apps.
- **Menu bar**: Open App Search, Clipboard History, or Quick Scratchpad, retry
  global shortcuts, or quit SweetMX
- **Clipboard history** keeps plain text and PNG or TIFF images. SweetMX
  checks for copies about every 200 ms while capture is enabled. If several
  copies replace each other before a check, only the latest can be captured.
- **Liquid Glass panel**: The launcher is a glass panel that opens on the screen
  under the pointer. It does not take focus from the app that will receive a
  paste.
- **Escape Key**: Press `Esc` to dismiss the launcher
- **Uninstall**: Press `Cmd+U` (or choose **Uninstall…** from the row menu) to
  uninstall the selected app (on by default; opt out with
  `Uninstall.enabled = false`; see [docs/UNINSTALL.md](docs/UNINSTALL.md)). It
  works in app search only, moves chosen items to Trash only, and hands off to
  Finder for macOS administrator authentication when needed.
- **Window Manager** (off by default): Turn on **Window Manager** in the
  SweetMX menu to tile windows on an infinite 2D grid of virtual workspaces
  with zoomable split trees and no SIP changes. See
  [docs/WINDOW-MANAGER.md](docs/WINDOW-MANAGER.md) and
  [Resources/window-manager.example.toml](Resources/window-manager.example.toml).
  - **Permission:** Tiling needs the Accessibility permission (**System
    Settings → Privacy & Security → Accessibility** on macOS 26, or **Device
    Control & Data Access** on macOS 27). Turning the switch on prompts once if
    not yet granted.
  - **Menu bar indicator:** While active, SweetMX shows the focused display's
    workspace name and zoom depth (such as `1`, `W`, or `1 z2`) right beside
    its menu bar icon.
  - **Shortcuts & config:** Customize gaps, named workspaces, key bindings, and
    per-app `[[rules]]` in
    `~/Library/Application Support/SweetMX/window-manager.toml` and reload live
    with `Ctrl+Opt+R`. Default shortcuts use `Cmd+1`–`Cmd+9`/`Cmd+0` for
    workspaces `1`–`10` (disable conflicting macOS **Switch to Desktop** or
    Screenshot shortcuts in **System Settings → Keyboard → Keyboard
    Shortcuts** if enabled), `Opt+<letter>` for letter workspaces, and
    `Ctrl+Opt` for grid navigation, splits, and zoom.
  - **Trackpad gestures:** Supports 4-finger swipes for grid navigation and
    4- or 5-finger pinches for zoom when bound in `[bindings]`. Disable
    competing macOS multi-finger gestures under **System Settings → Trackpad →
    More Gestures** (SweetMX checks read-only and shows a one-time notice if
    conflicts are enabled).
- **No Dock Icon**: Runs as a background application (LSUIElement style)

## Project Structure

- `Sources/SweetMX/` - Domain-grouped app target (`main.swift` entry point at
  root):
  - `App/` - `AppDelegate.swift`, `AppStatusMenuController.swift`,
    `AppTelemetry.swift`, global hotkeys, and relaunch/login helpers
  - `Clipboard/` - `@MainActor` `ClipboardManager.swift`, `ClipboardHistoryStore.swift`,
    clip models, image storage, search index, and replay
  - `Search/` - `FuzzyMatcher.swift`, `ApplicationIndexer.swift`,
    `SearchService.swift`, scan roots, and recent apps
  - `Settings/` - `AppSettingsSnapshot.swift`, `AppSettingsReconciler.swift`,
    `AppSettingsStore.swift`, and `LegacyDataMigration.swift`
  - `Scratchpad/` - Markdown engine, `ScratchpadTokens.swift`, editor/pasteboard
    hardening, styling/drawing, store, and `#if DEBUG` `Dogfood/`
  - `WindowManager/` - `WindowManagerController.swift`, `WMConfigController.swift`,
    `WMSystemEventBridge.swift`, `WindowManagerMenu.swift`, gestures, and
    `#if DEBUG` control socket
  - `Models/`, `Shell/`, `Uninstall/`, `UI/`, `Protocols/`, `System/` -
    Observable launcher models, panel shell, uninstaller, SwiftUI views, and
    system seams
- `Sources/WMCore/` - Acyclic Foundation-only window manager model, layout math,
  versioned session snapshot and replay, TOML config loader, and per-app rules
- `Sources/WMPlatform/` - Off-main-actor Accessibility window engine, owned
  tiling collaborators, multi-display topology, Carbon hotkey registry,
  isolated `Touch.swift` / `TouchMonitor.swift`, hardened storage, and rescue

## Contributing

Issues are welcome. Only project collaborators can open pull requests. See
[CONTRIBUTING.md](CONTRIBUTING.md).

## Security

Do not report security problems in public issues. See
[SECURITY.md](SECURITY.md) for the private reporting path.

## License

SweetMX is released under the [MIT License](LICENSE).
