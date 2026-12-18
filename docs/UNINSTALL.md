# Uninstalling an App with SweetMX

SweetMX moves the app selected in app search—and any related files you choose—to
Trash. It never permanently deletes files.

## Turning Uninstall Off

Uninstall is on by default in app search (`Uninstall.enabled`). Press `Cmd+U` on
a selected app or choose **Uninstall…** from its row context menu.

```sh
defaults write com.sagmans.sweetmx Uninstall.enabled -bool false   # disable
defaults delete com.sagmans.sweetmx Uninstall.enabled             # restore default
```

When disabled, `Cmd+U` passes through and the row menu and footer hide it.
SweetMX reads `Uninstall.enabled` on every use with no restart needed.

## Usage and Selection

1. Open app search, select an app, and press `Cmd+U` (or right-click →
   **Uninstall…**). Only one uninstall runs at a time.
2. Review the app name, path, size, any notices, and related rows.
3. Choose **App only** (default) or **App and all related files** (`Cmd+A`
   toggles both, or clears all ticks when every selectable row is ticked), or
   move with `Up`/`Down` and toggle individual rows with `Space` or click.
4. Press `Cmd+Return` or click **Move N items to Trash (size)** (`Return` alone
   does nothing; `Esc` or **Cancel** closes without changes).

Selectable rows appear under **Also move to Trash** with removal-cost captions;
non-removable rows appear under **Not removed by SweetMX** with a lock reason
and **Show in Finder**. **Matched by name** and **Listed by Homebrew** marks
appear only on selectable rows—locked rows omit both marks so the lock reason
stays clear.

## Related Files

SweetMX scans only specific folders under `~/Library` using the app's exact
bundle ID (marking folders too large to measure cheaply as `"size unknown"`):

| Kind | Paths under `~/Library` | Removal Effect |
| --- | --- | --- |
| Settings | `Preferences/<bundle ID>.plist` | App resets to defaults |
| Cache | `Caches/<bundle ID>` | Rebuilt when needed |
| Web data | `HTTPStorages/<bundle ID>`, `HTTPStorages/<bundle ID>.binarycookies`, `WebKit/<bundle ID>` | Clears site data and sessions |
| Logs | `Logs/<bundle ID>` | Clears diagnostic history |
| App data | `Application Support/<bundle ID>` | Can hold accounts, history, and documents |
| Sandbox data | `Containers/<bundle ID>`, `Application Scripts/<bundle ID>` | macOS-protected folders (always locked) |

Two secondary discovery paths exist:

- **Matched by name:** Folders in `Application Support`, `Caches`, or `Logs`
  matching the app name are selectable only when the name has at least 4
  characters and no other installed app shares that Finder or file name.
- **Listed by Homebrew:** Cask receipt `zap` entries pointing one level inside
  the table's folders or `Group Containers` (no wildcards or `..`) are
  selectable only when named strictly after the bundle ID or unique app name;
  sandbox and `Group Containers` entries remain locked.

Locked rows show the highest-priority reason from top to bottom:

1. App code signature does not match its bundle ID (`identity` unverified).
2. Another app has the same bundle ID, or a matching name when its bundle ID
   cannot be read (checked across the app index and Launch Services).
3. `Protected by macOS.` (sandbox `Containers`, `Application Scripts`, or
   `Group Containers`).
4. App indexing is still incomplete so duplicates cannot be ruled out.
5. `Matches the app name only.` (short or ambiguous name).

## Safeguards and Notices

SweetMX moves items only to Trash (zero permanent-delete code paths), never runs
as root, never executes shells or `brew`, and logs only operations,
private-marked paths, and error codes.

SweetMX refuses to move `/System/` apps, non-`.app` targets, symlinked apps,
unreadable bundle IDs, SweetMX itself, required `com.apple.*` apps (outside
developer tools, GarageBand, iMovie, Keynote, Numbers, and Pages), system
extensions, and security software (**Little Snitch**). Refused sheets replace
Move with **Show in Finder** (or `https` **Open uninstall instructions** links
for Little Snitch).

Non-blocking notices inform without preventing removal:

- **Installed with Homebrew:** Displays the copyable command
  `brew uninstall --cask <token>` when a cask receipt links to this exact app
  (never executed by SweetMX).
- **Vendor uninstaller:** Offers an `https` link to vendor instructions for
  **Docker Desktop** and **Karabiner-Elements**.

## Open Apps, Permissions, Results, and Restore

- **Open apps:** SweetMX requests a graceful quit and waits up to `10 s`. If
  the app stays open (for example with unsaved documents), nothing moves; SweetMX
  never force-quits apps.
- **Administrator permission (Finder hand-off):** SweetMX tries a direct
  same-user Trash move first. If macOS refuses permission on the app bundle,
  SweetMX re-verifies app identity and ancestor/target symlinks, then sends a
  structured `core`/`delo` Apple Event to Finder so macOS owns the administrator
  password prompt. Related items never go to Finder; if the app stays in place,
  all ticked related items stay untouched (`"Kept because the app did not
  move."`).
- **Results and restore:** If any item fails, a result sheet reports per-item
  status and **Show in Finder** buttons (deferred to the next launcher open if
  the launcher closed mid-move). Every moved item sits in Trash and restores via
  Finder **File → Put Back** until Trash is emptied.

## Maintainer Invariants

Implementation spans `Sources/SweetMX/Uninstall/`, `Sources/SweetMX/System/`,
and `Sources/SweetMX/UI/Uninstall*` (see [ARCHITECTURE.md](ARCHITECTURE.md),
[SECURITY.md](../SECURITY.md#application--storage-security-model), and
[TESTING.md#uninstall-tests](TESTING.md#uninstall-tests)):

- **Exhaustive copy & shared root:** User strings compile-check through
  `DesignTokens.Copy` switches in `DesignTokens+Uninstall.swift`; `UserLibrary`
  owns the single `~/Library` root and `minimumDepth = 2`.
- **Pipeline order:** `UninstallTargetResolver` -> `HomebrewReceipt` ->
  `RelatedItemScanner` -> `UninstallNotice` -> `UninstallSheetModel` ->
  `UninstallExecutor` (which re-verifies bundle identity, symlink checks, and
  `~/Library` membership right before every move).
- **Protected folders:** `Containers` and `Application Scripts` use a single
  non-following `FileSystemProtocol.itemKind` check without reading contents or
  sizes; `Group Containers` is never queried by bundle ID.
- **Symlink vs APFS firmlink rule:**
  `FileSystemProtocol.hasSymbolicLinkComponent(..., allowingSealedRootLinks: true)`
  exempts sealed root symlinks (`["/var", "/tmp", "/etc"]`) only as ancestors,
  while `resolvesInPlace` preserves APFS firmlinks such as `/Applications` and
  `/Users` without relaxing symlink rejection.
- **Dependency seams:** `UninstallDependencies` injects protocol seams with no
  `WorkspaceProtocol` force-quit API, and `UninstallPolicy.finderHandOffEnabled`
  parameterizes `UninstallExecutor` so tests verify both modes.
