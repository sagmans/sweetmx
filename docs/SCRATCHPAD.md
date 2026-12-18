# Quick Scratchpad

Quick Scratchpad is a floating Liquid Glass Markdown to-do pad that stays
accessible alongside any app.

## Opening and Panel Behavior

- **Toggle shortcut:** Press `Cmd+Opt+.` (configurable under **Global
  Shortcuts** in the menu bar; fallback `Cmd+F3`), or choose **Quick
  Scratchpad** from the SweetMX menu.
- **Placement and size:** Opens lazily as a resizable floating panel
  (`320..960 × 260..960 pt`, default `440×520 pt`) on the screen under the
  pointer, stays visible across Spaces and full-screen apps without stealing
  activation from your frontmost app, and remembers its relative size and
  position across restarts.
- **Dismissal:** Press `Esc` (ignored during active IME text composition),
  toggle the shortcut, or click close.

## Markdown Syntax, Lists, and Shortcuts

Moving the caret onto formatted lines or code fences reveals raw Markdown markers
without adding Undo entries.

| Element | Syntax / Trigger | Behavior |
| --- | --- | --- |
| Headings | `#`, `##`, `###` | Styled levels 1–3 |
| Blockquotes | `> text` | Consecutive quote lines share one continuous accent bar |
| Tasks | `- [ ]`, `- [x]`, `* [ ]`, `* [x]`, or `[]` + Space | Clickable checkboxes (typing `[]` + Space expands outside code fences) |
| Task toggle | `Cmd+Return` or checkbox click | Toggles check state or turns a line into `- [ ]` |
| Lists | `-`, `*`, `+`, `1.`–`N.` + Space | Hanging indents align wrapped lines; `Tab` / `Shift+Tab` indents or outdents `2` spaces (`16`-space max hanging indent) |
| List continuation | `Return` | Continues tasks, bullets, and incremented numbers; clears empty prefix on second `Return` |
| Clear Done | **Clear Done** footer button | Deletes clearable completed items while keeping checked parents of open subtasks in one Undo step |
| Fenced code | ` ```lang ` (`>= 3` backticks) | Supports nested `4+`-backtick outer blocks and unclosed EOF fences; hides inactive raw backticks inside rounded cards with optional language labels |
| Inline styles | `**bold**` (`Cmd+B`), `*italic*` / `_italic_` (`Cmd+I`), `` `code` `` (`Cmd+E`), `~~strike~~` (`Cmd+Shift+X`) | Wrap/unwrap selection or word; inline code renders inside rounded padded pills |
| Links | `[label](url)` or bare `http://` / `https://` | Opens verified `http` / `https` URLs only; unsafe schemes stay plain unlinked text |

Standard editing shortcuts (`Cmd+A/C/V/X/Z/Shift+Z`) work inside the floating
panel. For pasting clips directly from Clipboard History without altering the
system clipboard, see [CLIPBOARD.md](CLIPBOARD.md#replaying-and-pasting-clips).

## Storage and Recovery

Notes save automatically as plain UTF-8 Markdown in
`~/Library/Application Support/SweetMX/scratchpad.md` (`512 KiB` limit) and
flush when you close the panel, put the Mac to sleep, or quit SweetMX:

| State | Behavior |
| --- | --- |
| Normal | Autosaves up to `512 KiB` with owner-only `0600` file permissions |
| Over `512 KiB` | Keeps editing in RAM, pauses disk writes, and shows a warning banner until size drops |
| Corrupt UTF-8 | Locks editing read-only; offers **Retry** and **Start Fresh** |
| Unsafe path or permissions | Locks editing read-only on symlinks, hardlinks, foreign ownership, loose permissions, or oversized disk files; offers **Retry** only and rechecks on reopen |

## Maintainer Invariants

Implementation lives in `Sources/SweetMX/Scratchpad/` (`ScratchpadController`,
`ScratchpadPanel`, `ScratchpadModel`, `ScratchpadStore`, `ScratchpadView`,
`ScratchpadTextView`, `ScratchpadTextView+Pasteboard.swift`, `Markdown*`, and
`#if DEBUG` `Dogfood/`):

- **Panel & frame:** Uses a borderless `.nonactivatingPanel` `.floating` `NSPanel`
  joining all Spaces + full-screen auxiliary (omitting `.transient` so it stays
  open beside other apps), saves normalized `(relX, relY, width, height)` under
  `Scratchpad.frame` (`250 ms` debounce, synced to `app-settings.json`), and
  dismisses on `Esc` only when `hasMarkedText()` is false.
- **Engine & TextKit bounds:** Parsers operate on UTF-16 `NSRange`s
  (`maxHeadingLevel = 3`, hanging-indent cache up to 6-digit ordered numbers,
  inactive fence font `0.001 pt` / `0.5 pt` max height, `>= 10 pt` language
  badge clearance). Active-line reveal uses `disableUndoRegistration`;
  incremental 3-line fence-parity restyling and a TextKit 1 viewport cache keep
  updates `O(log B + K)`. Layout and styling collaborators parameterize on
  `NSTextView`, never `ScratchpadTextView`.
- **Pasteboard & link isolation:** `ScratchpadController` implements
  `InProcessPasteTarget` (`"Paste Clip"` undo step), `ClipboardSourceTextView`
  tags copies/cuts with `org.nspasteboard.source`,
  `ScratchpadTextView+Pasteboard.swift` restricts paste, copy, and drag strictly
  to `.string` (rejecting HTML, RTF, attachments, and file drops and preventing
  hidden `0.001 pt` markers from leaking as RTF), and `MarkdownSyntax.safeHTTPURL`
  permits only `http`/`https` URLs with a non-empty host.
- **Storage state machine:** `ScratchpadStore` serializes `200 ms` coalesced
  writes on `ioQueue` (plus synchronous hide/`willSleepNotification`/exit
  flushes) through `WMPlatform.PrivateFileStore` (`0700` dir, `0600` file,
  `O_NOFOLLOW`, `st_nlink == 1`, `fsync`, atomic `renameat`), enforcing `.active`,
  `.overLimit`, `.corrupt`, and `.refusedUnsafe` (`"Clear Done Tasks"` Undo
  step for **Clear Done**).
- **Verification:** Run `make scratchpad-dogfood` for the `#if DEBUG` isolated
  Retina suite; see [SCRATCHPAD-DOGFOOD.md](SCRATCHPAD-DOGFOOD.md) and
  [ARCHITECTURE.md](ARCHITECTURE.md).
