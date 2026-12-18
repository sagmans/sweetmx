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

### Update checks

SweetMX checks for new releases at most once a day and on demand via
**Updates → Check for Updates Now** in the menu bar. Notices never download or
install anything: Homebrew installs get `brew upgrade --cask sweetmx`, and
disk-image installs get a link to the GitHub release page.

**What SweetMX sends:** one unauthenticated HTTPS `HEAD` request to
`https://github.com/sagmans/sweetmx/releases/latest` using an ephemeral session
(no cookies, cache, or credentials), fixed headers (`User-Agent: SweetMX`,
`Accept: */*`, `Accept-Language: *`, `Accept-Encoding: identity`,
`Cache-Control: no-cache`), no redirect following, a 10-second timeout, a
128-byte `Location` header cap, and a 4 KiB response limit. It reads only the
redirect target matching
`https://github.com/sagmans/sweetmx/releases/tag/v<major>.<minor>.<patch>` and
sends nothing about you, your Mac, your macOS version, your locale, or your
installed SweetMX version (GitHub sees only standard network transport metadata
such as your IP address).

**How to turn it off:** uncheck **Updates → Check for Updates Automatically**
in the SweetMX menu, or run:

```bash
defaults write com.sagmans.sweetmx UpdateCheck.enabled -bool false
```

When turned off, SweetMX makes no network requests unless you explicitly click
**Check for Updates Now**. Failed, malformed, or oversized responses leave the
menu unchanged and are logged once per repeated failure reason until a check
succeeds.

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

Run the unit and integration suite or full local verification:

```bash
swift test    # Swift unit and integration tests
make test     # Swift suite plus Python policy and WM scenario checks
make hooks    # Enable local git hooks (tool pins live in mise.toml)
```

See [docs/TESTING.md](docs/TESTING.md) for coverage reports, hook gates, and
live checks, [docs/WM-TESTING.md](docs/WM-TESTING.md) for window manager
scenarios, and [docs/PERFORMANCE.md](docs/PERFORMANCE.md) for `make benchmark`
and `make profile-app`.

## Features

- **Global shortcuts:** Open App Search (`Cmd+Space`), Clipboard History
  (`Opt+Space`), and Quick Scratchpad (`Cmd+Opt+.`), or switch presets under
  **Global Shortcuts** in the menu bar.
- **App Search:** Fuzzy-searches installed apps and launches or focuses running
  apps (switching workspaces when the Window Manager is active).
- **Clipboard History:** Captures copied text and PNG/TIFF images (`Opt+Space`)
  for preview, copy (`Opt+Return`), or paste (`Return`). See
  [docs/CLIPBOARD.md](docs/CLIPBOARD.md).
- **Quick Scratchpad:** Floating Liquid Glass Markdown to-do pad (`Cmd+Opt+.`)
  with live formatting, interactive checkboxes, and private `0600` storage. See
  [docs/SCRATCHPAD.md](docs/SCRATCHPAD.md).
- **App Uninstall:** Press `Cmd+U` (or right-click → **Uninstall…**) in app
  search to move an app and chosen `~/Library` files to Trash. See
  [docs/UNINSTALL.md](docs/UNINSTALL.md).
- **Window Manager (off by default):** Multi-display 2D workspace grid with
  zoomable split trees and optional trackpad gestures configured in
  `window-manager.toml`. See [docs/WINDOW-MANAGER.md](docs/WINDOW-MANAGER.md)
  and
  [Resources/window-manager.example.toml](Resources/window-manager.example.toml).
- **Menu bar & Glass Panel:** Runs without a Dock icon (`LSUIElement`),
  manages **Global Shortcuts**, **Window Manager**, **Launch at Login**,
  **Updates**, and **Relaunch to Enable Paste** when needed, and dismisses with
  `Esc`.

## Project Structure

- `Sources/SweetMX/` - `@MainActor` app shell, launcher UI, search, settings,
  clipboard, scratchpad, uninstall, updates, and WM bridge.
- `Sources/WMCore/` - Foundation-only window manager state, reducer, layout
  math, session replay, and TOML config parser.
- `Sources/WMPlatform/` - Nonisolated Accessibility engine, display topology,
  Carbon hotkeys, trackpad gesture driver, crash rescue, and hardened storage.
- `Sources/WMControl/`, `Sources/wm-sim/`, `Sources/wmctl/`,
  `Sources/wm-windows/` - Development and `#if DEBUG` simulation and test tools
  (excluded from Release builds).

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for target isolation,
startup/exit lifecycle, domain DAGs, and data storage paths.

## Contributing

Issues are welcome. Only project collaborators can open pull requests. See
[CONTRIBUTING.md](CONTRIBUTING.md).

## Security

Do not report security problems in public issues. See
[SECURITY.md](SECURITY.md) for the private reporting path.

## License

SweetMX is released under the [MIT License](LICENSE).
