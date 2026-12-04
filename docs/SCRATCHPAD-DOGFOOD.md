# Quick Scratchpad Real-App Dogfooding Playbook

This playbook defines the permanent real-app dogfooding matrix, quantitative
typography and layout metrics, and Retina visual-inspection rubric for SweetMX
Quick Scratchpad.

Every scenario drives the actual `SweetMX` debug executable hosting
`ScratchpadPanel`, `ScratchpadView`, `ScratchpadTextView`,
`ScratchpadController`, `ScratchpadModel`, and `ScratchpadStore` on macOS 26+
Liquid Glass.

## Safety & Isolation Guarantees

The dogfood runner (`Sources/SweetMX/Scratchpad/Dogfood/`) compiles strictly
under `#if DEBUG` and never touches a user's live environment:

- Runs with `.accessory` activation policy and skips `AppDelegate`,
  `RelaunchHandoff`, `LegacyDataMigration`, `AppSettingsStore`,
  `HotkeyManager`, `ClipboardManager`, `ApplicationIndexer`, and
  `WindowManagerController`.
- Never stops, signals, or replaces `/Users/dev/Applications/SweetMX.app` or
  any already-running `SweetMX` process.
- Uses a fresh `0700` temporary working directory with an isolated `0600`
  `scratchpad.md` and an ephemeral `UserDefaults` suite removed on exit.
- Renders a dedicated backdrop window directly beneath `ScratchpadPanel` so
  macOS 26 Liquid Glass composites deterministically with zero desktop or chat
  content leakage in screenshots.
- Fails closed on startup unless both `SWEETMX_SCRATCHPAD_DOGFOOD_DIR` and
  `SWEETMX_SCRATCHPAD_DOGFOOD_OUT` are existing, non-symlink, user-owned `0700`
  directories.
- Proved absent from the Release binary by `scripts/check-release-binary.sh`
  (`make release-check`).

## Running the Real-App Suite

Requires an unlocked Retina display (`@2x`) and Screen Recording access for the
invoking terminal:

```bash
# Run all 40 scenarios (outputs to .build/scratchpad-dogfood/latest)
make scratchpad-dogfood

# Save metrics JSON, summary, and @2x PNGs to a custom 0700 folder
DOGFOOD_OUT=/tmp/scratchpad-after make scratchpad-dogfood

# Filter specific scenarios or groups (comma- or space-separated)
make scratchpad-dogfood SCENARIOS="D01,D05,E04"
```

Outputs written into `DOGFOOD_OUT`:

| File / Folder      | Contents                                                    |
| ------------------ | ----------------------------------------------------------- |
| `report.json`      | Full machine-readable report with every scenario and metric |
| `summary.txt`      | Human-readable PASS/FAIL digest listing every failed metric |
| `screenshots/*.png`| Real WindowServer-composited `@2x` Retina panel captures    |

## Quantitative Metrics Schema & Pass/Fail Thresholds

Each scenario records one or more `DogfoodMetricJSON` entries (`name`,
`passed`, `value`, `threshold`, `unit`, `detail`) inside `report.json`. A
scenario passes only when every recorded metric passes.

| Metric Family | Exact Metric Names | Pass Threshold | Unit |
| --- | --- | --- | --- |
| Retina capture | `screenshot.<name>.retina_2x` | Exact `@2x` pixel dimensions (`±2 px`) | `px` |
| Placeholder alignment | `placeholder.dx`, `placeholder.dy` | `dx <= 0.5`, `dy <= 1.0` | `pt` |
| Caret geometry | `caret.empty_height`, `task.empty_caret_height`, `code.unclosed_eof_caret_height`, `caret.min_height_across_empty_lines` | `>= 14.0` | `pt` |
| Panel chrome fit | `header.overflow`, `header.overlap`, `footer.overflow`, `footer.overlap`, `footer.max_item_height`, `*.items_visible`, `*.min_item_width` | Overflow `<= 0.5`, overlap `<= 0.5`, footer item height `<= 22.0` (zero keycap wrap), width `>= 12.0` | `pt` |
| Checkbox vertical alignment | `checkbox.max_vertical_offset`, `checkbox.vertical_spread` | `<= 0.5` optical offset from `baseline - capHeight/2`; `<= 0.5` spread across first/mid/wrapped/EOF | `pt` |
| Checkbox horizontal rhythm | `checkbox.toggle_jitter_x`, `checkbox.body_gap` | Toggle jitter `<= 0.25`; box-to-body gap in `[4.0, 9.0]` | `pt` |
| List hanging indent | `list.hanging_indent_max_drift` | `<= 0.5` across tasks, bullets, and 1/2/3-digit ordered lists at depths `0..16` | `pt` |
| Fenced code cards | `code.card_count`, `code.inactive_raw_fences_visible`, `code.inactive_plain_fence_height`, `code.active_fence_revealed` | Distinct card per block; `0` visible raw inactive ticks; plain/closing fence height `<= 2.0`; active fence font `>= 10.0` | `count` / `pt` |
| Fenced code spacing | `code.card_outer_gap`, `code.card_inner_pad_x`, `code.card_inner_pad_y`, `code.card_pad_y_asymmetry` | Outer gap `>= 4.0`; inner X `>= 6.0`; inner Y `>= 4.0`; top/bottom asymmetry `<= 4.0` | `pt` |
| Blockquotes | `blockquote.continuous_bar_count`, `blockquote.bar_to_text_gap`, `blockquote.min_line_height_diff` | 1 continuous bar per contiguous quote; gap in `[6.0, 11.0]`; line height within `0.5` of body | `count` / `pt` |
| Headings | `heading.line0_extra_top_offset`, `heading.scale_hierarchy` | Line-0 extra top offset `<= 2.0`; `H1 > H2 > H3 > Body` | `pt` |
| Collapsed links | `link.phantom_extra_width`, `link.safe_https_linked`, `link.unsafe_schemes_blocked` | Extra width `<= 0.5`; `https` linked; `javascript:` / `file:` unlinked | `pt` / `bool` |
| Scroll & interaction | `scroll.bottom_breathing_room`, `scroll.checkbox_click_works`, `checkbox.hover_pointing_hand`, `checkbox.accepts_first_mouse` | Bottom padding `>= 8.0`; scrolled click toggles; hover sets pointing hand | `pt` / `bool` |
| Incremental styling | `code.incremental_parity`, `code.reclose_incremental_parity` | 100% attribute fingerprint match against full restyle | `bool` |
| Hardening & persistence | `clipboard.plain_types_only`, `clipboard.rejects_html_rtf`, `clipboard.copy_raw_markdown`, `persistence.file_mode_0600`, `persistence.reopen_exact_bytes`, `banner.*` | Exact boolean/mode compliance (`0600`, plain UTF-8 only, all 3 banners verified) | `bool` / `octal` |
| Rendered-pixel WCAG contrast | `contrast.*` | `>= 4.5:1` for headings, body, tasks, inline, and code; `>= 3.0:1` for placeholder over Liquid Glass | `ratio` |

## Scenario Matrix (40 Scenarios across Groups A–F)

### Group A — Empty State, Placeholder, Panel Chrome & Liquid Glass Backdrops

| ID | Panel Size & Mode | What It Verifies |
| --- | --- | --- |
| `A01_empty_default_dark` | `440×520`, Dark, clean | Placeholder vs typed line-1 `(dx, dy)`, empty caret height, header/footer fit, `Clear Done` hidden, placeholder WCAG contrast. |
| `A02_empty_default_light` | `440×520`, Light, clean | Same empty-state alignment, chrome fit, and placeholder legibility in Light appearance. |
| `A03_min_width_chrome_dark` | `320×420`, Dark, clean | Narrowest allowed width with task badge and `Clear Done` simultaneously visible: zero clipping, truncation, or keycap overlap. |
| `A04_min_width_chrome_light` | `320×420`, Light, clean | Same min-width chrome stress test in Light appearance. |
| `A05_wide_panel_dark` | `680×640`, Dark, clean | Wide panel text container width, code card alignment, and balanced header/footer margins. |
| `A06_busy_backdrop_contrast` | `440×520`, Dark & Light, busy | High-contrast striped/text adversarial backdrop behind Liquid Glass verifying WCAG contrast on heading, body, and code card pixels. |

### Group B — Tasks, Checkboxes, Nesting, Hanging Indent & `Clear Done`

| ID | Panel Size & Mode | What It Verifies |
| --- | --- | --- |
| `B01_task_vertical_alignment` | `440×520`, Dark | Optical vertical centering of checkboxes on line 0, middle line, wrapped 3-line task, and EOF last line (`<= 0.5 pt` offset and spread). |
| `B02_task_horizontal_toggle_jitter` | `440×520`, Dark | Zero horizontal body drift (`<= 0.25 pt`) when toggling via `Cmd+Return` and real checkbox click; visual gap in `[4, 9] pt`. |
| `B03_task_bracket_space_and_shortcuts` | `440×520`, Dark | Live typing `[]` + Space expansion, Return continuation, `Cmd+Return` toggle, Return clearing empty prefix, and `* [ ]` asterisk tasks. |
| `B04_task_wrapped_indent_depths` | `440×520`, Dark | Multi-line wrapped tasks at `0, 2, 4, 6, 8, 16, 20` spaces proving hanging indent aligns under line-1 body within `<= 0.5 pt` up to clamp. |
| `B05_task_empty_line_and_caret` | `440×520`, Dark | Empty task lines (`- [ ]`) mid-doc and EOF keep optical checkbox alignment and full body-height caret (`>= 14 pt`). |
| `B06_task_click_hit_testing` | `440×520`, Dark | `acceptsFirstMouse`, pointing-hand cursor on hover, clicking wrapped task checkbox toggles, clicking body text does not toggle. |
| `B07_task_completed_rich_unicode` | `440×520`, Dark & Light | Completed tasks with bold, italic, inline code, links, strikethrough, Turkish diacritics (`ğüşöçıİ`), and emoji (`🚀✅🧪`). |
| `B08_task_clear_done_subtrees` | `440×520`, Dark | `Clear Done` preserves checked parents owning unchecked subtasks, removes clearable leaves/subtrees, and restores in one `Cmd+Z`. |
| `B09_task_light_mode` | `440×520`, Light | Full checked/unchecked/nested/wrapped task matrix over Light Liquid Glass with WCAG contrast verification. |
| `B10_task_min_width_wrapping` | `320×420`, Dark | Nested wrapped tasks + visible `Clear Done` at minimum `320 pt` width. |

### Group C — Bullets & Ordered Lists

| ID | Panel Size & Mode | What It Verifies |
| --- | --- | --- |
| `C01_bullets_markers_and_wrapping` | `440×520`, Dark | `-`, `*`, and `+` bullets wrapping at depths `0, 2, 4, 6, 8` spaces with `<= 0.5 pt` hanging-indent drift. |
| `C02_ordered_lists_digit_widths` | `440×520`, Dark | `1.`, `9.`, `10.`, `99.`, `100.`, and indented `10.` wrapping cleanly under line-1 body text across 1-, 2-, and 3-digit widths. |
| `C03_list_return_and_tab_indent` | `440×520`, Dark | Live Return continuation (`9. -> 10. -> 11.`), `Tab` indent (+2 spaces), and `Shift+Tab` outdent (-2 spaces). |
| `C04_lists_light_mode` | `440×520`, Light | Bullets and multi-digit ordered lists in Light appearance. |

### Group D — Multi-Line Fenced Code Blocks

| ID | Panel Size & Mode | What It Verifies |
| --- | --- | --- |
| `D01_fence_inactive_vs_active_dark` | `440×520`, Dark | Inactive opening/closing fences hide raw backticks cleanly (optional tidy language badge), outer gap `>= 4 pt`, balanced padding; active line reveals fences for editing. |
| `D02_fence_inactive_vs_active_light` | `440×520`, Light | Same inactive collapse vs active reveal plus Light-mode card contrast and border clarity. |
| `D03_fence_live_keystroke_authoring` | `440×520`, Dark | Typing opening fence, multi-line body with blank & indented lines, closing fence, and trailing prose matches full restyle byte-for-byte. |
| `D04_fence_internal_blank_and_wrapping` | `440×520`, Dark | Blank lines, indented long wrapped lines, and Markdown lookalikes (`#`, `- [ ]`, `>`, `**b**`, `[l](url)`) inside fences never misparse. |
| `D05_fence_adjacent_blocks` | `440×520`, Dark | Two adjacent fenced blocks with 0 blank lines between them plus a third after 1 blank line render as 3 distinct cards with `>= 4 pt` gaps. |
| `D06_fence_unclosed_at_eof` | `440×520`, Dark | Unclosed fence with trailing empty line at EOF keeps code card bounds and full caret height. |
| `D07_fence_four_backtick_nested` | `440×520`, Dark | Four-backtick outer fence containing literal 3-backtick lines renders as one intact code card. |
| `D08_fence_delete_and_readd_closer` | `440×520`, Dark | Deleting closing fence absorbs downstream task into code (`tasks = 0`); retyping closing fence restores task (`tasks = 1`) with full incremental parity. |
| `D09_fence_tall_40_lines_scroll` | `440×520`, Dark | 40-line code block scrolled top/mid/bottom preserves clean card rendering and copies exact raw Markdown with zero RTF flavors. |
| `D10_fence_no_language_tag` | `440×520`, Dark | Plain untagged ` ``` ` fence collapses both delimiters without dead blank rows and maintains balanced top/bottom padding and outer gaps. |

### Group E — Headings, Blockquotes, Inline Formatting & Links

| ID | Panel Size & Mode | What It Verifies |
| --- | --- | --- |
| `E01_headings_rhythm_and_active` | `440×520`, Dark & Light | Line-0 H1 carries no awkward extra top gap (`<= 2 pt`), H1/H2/H3 font scale strictly descends above body, inline bold/code inside headings renders cleanly. |
| `E02_blockquotes_continuous_bar` | `440×520`, Dark & Light | Consecutive quote lines share one unbroken vertical accent bar, bar-to-text gap sits in `[6, 11] pt`, line height matches body within `0.5 pt`. |
| `E03_inline_formatting_and_code_pills` | `440×520`, Dark & Light | Bold, italic, strikethrough, rounded/padded inline code pills with descenders (`gjpqy`), and `Cmd+B` wrap/unwrap toggle. |
| `E04_links_long_url_phantom_width` | `440×520`, Dark | Long Markdown link `[SpecDoc](https://...) NEXTWORD` leaves `<= 0.5 pt` extra space after label; `javascript:` and `file:` stay plain unlinked text. |
| `E05_caret_and_empty_lines` | `440×520`, Dark | Caret height stays `>= 14 pt` on empty paragraph, `#`, `>`, `- [ ]`, empty code line, and EOF. |

### Group F — Mixed Real-World Notes, Scroll, Clipboard, Persistence & Recovery

| ID | Panel Size & Mode | What It Verifies |
| --- | --- | --- |
| `F01_mixed_realistic_doc_dark_light` | `320`, `440`, `680` Dark & Light | Realistic mixed daily note combining headings, nested tasks, quotes, two adjacent code blocks, inline links, and 1–10 ordered lists across widths and appearances. |
| `F02_long_doc_120_lines_scroll` | `440×520`, Dark | 120-line document scrolled to bottom keeps `>= 8 pt` breathing room above the footer divider and toggles scrolled checkboxes accurately on click. |
| `F03_plain_text_copy_paste_undo` | `440×520`, Dark | Pasteboard exports only `.string`, rejects `.html` and `.rtf` reads, preserves raw Markdown on copy, and completes multi-step Undo/Redo cleanly. |
| `F04_persistence_hide_reopen_0600` | `440×520`, Dark | Flush writes exact UTF-8 bytes with `0600` mode inside `0700` dir; reopening via a fresh `ScratchpadStore` recovers identical text and summary. |
| `F05_recovery_banners` | `440×520`, Dark | `.overLimit` (>512 KiB warning), `.corrupt` (invalid UTF-8 + `Start Fresh` recovery), and `.refusedUnsafe` (`0644` + `Retry`-only + `chmod 0600` recovery). |

## Visual-Inspection Rubric for Retina Screenshots

Quantitative metrics catch layout regressions, while direct inspection of every
`@2x` Retina PNG catches optical craft defects numbers alone can miss. Inspect
every captured PNG in `DOGFOOD_OUT/screenshots/` against this checklist:

1. **Zero raw fence clutter:** Inactive fenced code blocks never show raw
   backtick lines inside the card, never show empty ghost rows above/below the
   code body, and show any language label subtly and cleanly.
2. **Card separation & padding:** Adjacent fenced code cards are visually
   distinct with crisp `>= 4 pt` vertical breathing room from headings, prose,
   tasks, and neighboring cards; inner left/right/top/bottom padding feels even.
3. **Optical checkbox alignment:** Every checkbox aligns optically with line-1
   uppercase text on the first line, middle lines, wrapped tasks, and the final
   EOF line with identical vertical placement and crisp stroke/checkmark edges.
4. **Hanging-indent precision:** Wrapped continuation lines of tasks, bullets,
   and 1/2/3-digit ordered lists start strictly flush underneath line 1's first
   body character across every indentation level.
5. **Continuous calm blockquotes:** Consecutive quote lines share one smooth
   vertical accent bar at a comfortable distance from the quote text, matching
   body vertical rhythm.
6. **Typographic hierarchy & inline polish:** Headings sit cleanly at line 0
   without pushed-down tops, inline code pills have balanced padding without
   clipping descenders, and long collapsed links leave zero awkward whitespace.
7. **Chrome fit & Liquid Glass legibility:** Header title, badge, and close
   button align cleanly; footer keycaps and `Clear Done` fit at `320 pt` width
   with zero clipping or crowding; Dark and Light modes stay sharp even over
   busy backdrops.
8. **Privacy check:** Every screenshot shows only the controlled backdrop
   around the rounded panel—never live desktop windows, chats, or user notes.
