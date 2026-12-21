# Security Policy

## Supported versions

Only the latest release receives security fixes.

## Report a vulnerability

Do not report a security problem in a public issue, pull request, or
discussion. Report it privately through
[GitHub private vulnerability reporting](https://github.com/sagmans/sweetmx/security/advisories/new)
with:

- The SweetMX version and macOS version
- Minimal steps to reproduce the issue
- Impact (for example, exposing clipboard history or bypassing file checks)

## What happens next

1. We acknowledge your report within 7 days.
2. We confirm the issue and agree on a fix plan.
3. We release the fix and publish an advisory (with credit if you choose).

SweetMX handles local clipboard history and Scratchpad notes, so issues that
expose stored content or weaken local file or bundle checks carry high
priority.

## Application & storage security model

- **`PrivateFileStore` (`Sources/WMPlatform/PrivateFileStore.swift`):**
  Protects `app-settings.json` (`64 KiB`), `app_usage.json` (`128 KiB`, `<= 500`
  standardized `.app` entries, zero query strings persisted), `scratchpad.md`
  (`512 KiB`), `wm-session.json` (`256 KiB`), and `wm-rescue.json` (`256 KiB`)
  under `~/Library/Application Support/SweetMX/`. Enforces `0700` owner-only
  directories (`O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`, tightening loose owned
  directories with `fchmod`), atomic `0600` temp replacements
  (`O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC`, `st_nlink == 1`, `geteuid()`,
  `fsync`, `renameat`), pre-write/unlink `fstatat` (`AT_SYMLINK_NOFOLLOW`),
  bounded `O_NONBLOCK` reads, and fail-closed `.refusedUnsafe` latches (see
  [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)).
- **`SystemFileManager` private files & bundle validation (`Sources/SweetMX/System/SystemFileManager.swift`):**
  Protects `clipboard_history.json` (`64 MiB` read cap) and `clipboard_images/`
  (`8 MiB`/image) with `0700`/`0600` (`fchmod` tightening on read/write), atomic
  temp writes (`O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC`, `st_nlink == 1`,
  `fsync`, `renameat`), and `O_NOFOLLOW | O_NONBLOCK` reads; on load errors,
  `storageWritesAllowed` stays `false` until a confirmed **Clear History**.
  `recent_applications.json` is written via `writePrivateFile` and read via
  `FileSystemProtocol`. Application discovery (`isApplicationBundle`) bypasses
  `NSBundle` caching and validates `Info.plist` via `O_DIRECTORY | O_NOFOLLOW`
  dirfd-pinned descriptor walks (`1 MiB`), rejecting executables outside the
  bundle root and limiting `XPC!` package types strictly to user-facing apps
  under `/System/Applications/` while failing closed on unexpected
  `LSBackgroundOnly`/`LSUIElement` values (`APPL` apps remain indexed so
  menu-bar utilities stay launchable).
- **Clipboard privacy & integrity ([docs/CLIPBOARD.md](docs/CLIPBOARD.md)):**
  Excludes `org.nspasteboard.ConcealedType`, `org.nspasteboard.TransientType`,
  and `.generatedClipboardContent`; validates `sourceBundleID` (<=255 chars,
  allowlisted character set); verifies stored image files by byte length and
  SHA-256 digest before display or replay; performs zero network sync.
- **Quick Scratchpad isolation ([docs/SCRATCHPAD.md](docs/SCRATCHPAD.md)):**
  `ScratchpadTextView+Pasteboard.swift` restricts copy, cut, paste, and
  drag-and-drop strictly to plain `.string` (`public.utf8-plain-text`),
  failing closed on HTML, RTF/RTFD, attachments, and file drops;
  `MarkdownSyntax.safeHTTPURL` links only `http://`/`https://` URLs with a
  host.
- **App Uninstall safety ([docs/UNINSTALL.md](docs/UNINSTALL.md)):**
  Trash-only removal (never `FileManager.removeItem` on user targets); refuses
  `/System/`, required Apple apps, SweetMX itself, symlinks, and bad plists;
  checks `SecStaticCode` bundle-ID binding; re-validates target and ancestor
  symlinks before quit and move; uses structured Apple Events (`core`/`delo`,
  never AppleScript text or shells) for Finder hand-off.
- **Log hygiene:** `OSLog` relies on default redaction for queries and clip
  payloads, and search-ranking persistence (`AppUsageStore`) logs only
  operation names without app names, bundle paths, or queries
  (`PasteRelaunch.swift` explicitly logs the app bundle path publicly on
  relaunch failures); release SAST (`.semgrep-swift.yml`) forbids `print`
  and `NSLog` in shipped targets.

## Window manager security model

SweetMX's tiling window manager ([docs/WINDOW-MANAGER.md](docs/WINDOW-MANAGER.md))
runs without weakening macOS protections:

- **No SIP changes:** Virtual workspaces run in user space via standard
  Accessibility (`AXUIElement`) APIs; System Integrity Protection stays enabled.
- **No global key event tap:** Carbon `RegisterEventHotKey`
  (`Sources/WMPlatform/KeyRegistry.swift`) registers only chords validated
  against `WMCore.KeyNames` (raw numeric key codes rejected; non-function keys
  require `cmd`/`opt`/`ctrl`). Unbound keystrokes never enter SweetMX, and
  disabling tiling unregisters every shortcut immediately.
- **Isolated private touch loader:** `Sources/WMPlatform/Touch.swift` is the
  sole file calling `dlopen(..., RTLD_NOW | RTLD_LOCAL)` / `dlsym` on
  `MultitouchSupport.framework` (never linked in `Package.swift`). Contact
  callbacks bound frame sizes with non-nil buffer checks, `GestureRecognizer`
  requires finite non-degenerate contacts, teardown unregisters and drains
  before `MTDeviceStop`, missing/changed symbols fail closed to `.unavailable`
  while keyboard bindings stay active, and macOS gesture conflict checks are
  strictly read-only.
- **Untrusted configuration handling:** `ConfigFile.swift` opens
  `window-manager.toml` with `O_RDONLY | O_NONBLOCK | O_CLOEXEC`, fails closed
  on broken symlinks (`lstat`), and verifies regular file, `geteuid()` owner,
  `S_IWOTH == 0`, UTF-8, and `<= 256 KiB`. `TOMLReader` enforces bounded
  subset limits, `ASCIIScalar` escapes control characters in diagnostics, and
  `AppRules` accepts only reverse-DNS ASCII bundle IDs (no regex, wildcards,
  shell, or network access).
- **Off-main-actor AX isolation & timeouts:** `WMPlatform` disables default
  main-actor isolation; AX calls execute on `WindowEngine`'s serial queue with
  250 ms timeouts, `CFGetTypeID` guards before `unsafeDowncast`, isolated
  `_AXUIElementGetWindow`, exponential backoff for stalled apps, 500 ms App
  Search focus timeout, and fail-closed lock-screen/fast-user-switching pauses.
- **Guaranteed window recovery:** `wm-rescue.json` and `wm-session.json` use
  `PrivateFileStore` plus `kern.bootsessionuuid` and WindowServer `ownerPID`
  validation with non-PII schemas. Turning WM off, quitting,
  `SIGTERM`/`SIGINT`/`SIGHUP`, fault signal handlers (with a 2 s `alarm`), and
  launch rescue restore hidden windows and delete `wm-rescue.json` once empty.
- **Development-only control socket:** Control-socket wire and server code
  compile only under `#if DEBUG`. The Unix socket enforces a `0700` dir
  (`lstat` symlink refusal), `0600` mode, `getpeereid` UID matching, bounded
  reads/writes, socket timeouts, and `SO_NOSIGPIPE`, and is proved absent from
  Release builds by `make bundle` and `make release-check`.

## Build, supply chain & release integrity

- **Hook gates (`.githooks/`):** Enforce `gitleaks` secret scans,
  `.semgrep-swift.yml` SAST (`--disable-nosem`), `osv-scanner`,
  `scripts/audit-swift-dependencies.sh` (queries `Package.resolved` Git
  revisions against `api.osv.dev` over HTTPS), `actionlint`/`zizmor`, and
  `lizard` complexity/duplication checks.
- **Signed & notarized releases ([RELEASE.md](RELEASE.md),
  [docs/RELEASE-REFERENCE.md](docs/RELEASE-REFERENCE.md)):**
  `scripts/release-env.sh` parses `.env` without `source`/`eval` and rejects
  symlinks and placeholders. Distribution builds sign with Developer ID
  (`--options runtime --timestamp`), pass 9-point `scripts/notary-check.sh`,
  notarize and staple both the app and `.dmg`, pass `make release-check`, and
  verify the GitHub `.dmg` signature and ticket before publishing the Homebrew
  cask.

## Update check security and privacy model

SweetMX's release update check is notice-only and fails closed at every network
and parsing boundary:

- **Fixed HTTPS endpoint and system TLS:** Requests target only
  `https://github.com/sagmans/sweetmx/releases/latest` over `HEAD` using the
  system's default TLS trust evaluation (TLS 1.2 minimum, no certificate or
  ATS exceptions).
- **Minimal stateless requests:** Each check uses a transient ephemeral
  `URLSession` (no cookies, disk cache, or credential storage) with fixed
  minimal headers (`User-Agent: SweetMX`, `Accept: */*`,
  `Accept-Language: *`, `Accept-Encoding: identity`, and
  `Cache-Control: no-cache`), sending no user, host, OS, locale, or installed
  app version data. Disabling automatic checks performs zero network requests.
- **Unfollowed redirects and zero-body reads:** Redirects are inspected and
  never followed, cookies are discarded, zero body bytes are read, responses
  require a redirect status with a `Location` header at most 128 bytes (4 KiB
  content-length cap) within a 10-second timeout.
- **Strict version allowlist and safe destinations:** Only `Location` targets
  matching
  `https://github.com/sagmans/sweetmx/releases/tag/v<major>.<minor>.<patch>`
  are accepted (no prereleases, query strings, fragments, or external hosts).
  Release page URLs are constructed from the constant prefix plus the
  validated version, and Homebrew upgrade commands require a validated local
  Caskroom symlink receipt.
