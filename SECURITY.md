# Security Policy

## Supported versions

Only the latest release gets security fixes.

## Report a vulnerability

Do not report a security problem in a public issue, pull request, or
discussion.

Report it privately through
[GitHub private vulnerability reporting](https://github.com/sagmans/sweetmx/security/advisories/new).
Include:

- The SweetMX version and the macOS version
- The steps that cause the problem
- What an attacker can do with it, for example read clipboard history

## What happens next

1. You get an answer within 7 days.
2. We confirm the problem and agree on a fix plan with you.
3. We release the fix, then publish an advisory. If you agree, the advisory
   gives you credit.

SweetMX stores clipboard history on your Mac, so problems that expose that
history to other apps or users have high priority.

## Window manager security model

SweetMX's tiling window manager is designed for daily use without weakening
macOS system protections:

- **No SIP changes:** Virtual workspaces run entirely in user space through
  standard Accessibility APIs and never require disabling System Integrity
  Protection.
- **No global key event tap:** Bound window manager shortcuts register through
  Carbon's `RegisterEventHotKey` against a fixed allowlist of key names in
  `WMCore`. Raw numeric key codes are rejected, unbound keystrokes never enter
  SweetMX, and turning the window manager off unregisters every shortcut
  immediately.
- **Untrusted configuration handling:** `window-manager.toml` is opened
  non-blocking, verified to be a regular file owned by the current user and not
  world-writable, capped at 256 KiB, and parsed by a strict zero-dependency
  TOML subset with exact line-numbered diagnostics. Configuration cannot
  execute shell commands or open network connections.
- **Off-main-actor isolation and timeouts:** Every cross-process Accessibility
  call runs off the main actor with a 250 ms per-call timeout and exponential
  backoff for stalled apps so a hung application never freezes App Search or
  Clipboard History.
- **Development-only control socket:** `wmctl` communicates over a Unix socket
  inside a `0700` user-owned directory (`0600` socket) with peer-UID
  verification (`getpeereid`). The entire control socket module compiles only
  under `#if DEBUG` and is proven absent from release executables by
  `make release-check`.
- **Guaranteed window recovery:** Turning tiling off, quitting SweetMX,
  `SIGTERM`/`SIGINT`/`SIGHUP`, fault signal handlers, and next-launch crash
  rescue (`wm-rescue.json` written atomically with `0700`/`0600` permissions
  and `O_NOFOLLOW`) restore hidden windows back onto a connected visible
  display and delete the rescue file once recovery completes.
