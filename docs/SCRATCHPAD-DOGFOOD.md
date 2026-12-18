# Quick Scratchpad Real-App Dogfooding Playbook

This playbook defines the real-app dogfooding guarantees, metric families,
command invocations, and Retina visual-inspection rubric for SweetMX Quick
Scratchpad (`Sources/SweetMX/Scratchpad/Dogfood/`). For user behavior and
storage design, see [SCRATCHPAD.md](SCRATCHPAD.md).

## Safety & Isolation Guarantees

The dogfood runner compiles strictly under `#if DEBUG` and never touches a
user's live environment:

- Runs with `.accessory` activation policy and skips `AppDelegate`,
  `RelaunchHandoff`, `LegacyDataMigration`, `AppSettingsStore`,
  `HotkeyManager`, `ClipboardManager`, `ApplicationIndexer`, and
  `WindowManagerController`.
- Never stops, signals, or replaces `~/Applications/SweetMX.app` or any
  already-running `SweetMX` process.
- Uses a fresh `0700` temporary working directory with an isolated `0600`
  `scratchpad.md` and an ephemeral `UserDefaults` suite removed on exit.
- Renders a dedicated backdrop window beneath `ScratchpadPanel` so macOS 26
  Liquid Glass composites deterministically with zero desktop or chat leakage.
- Fails closed on startup unless `SWEETMX_SCRATCHPAD_DOGFOOD_DIR` is set and
  both it and `SWEETMX_SCRATCHPAD_DOGFOOD_OUT` (which defaults to
  `SWEETMX_SCRATCHPAD_DOGFOOD_DIR` when unset; `scripts/scratchpad-dogfood.sh`
  sets both) are existing, non-symlink, user-owned `0700` directories outside
  `~/Library/Application Support/SweetMX/`.
- Proved absent from the Release binary by `scripts/check-release-binary.sh`
  (`make release-check`).

## Running the Real-App Suite

Requires an unlocked Retina display (`@2x`) and Screen Recording access for the
invoking terminal:

```bash
# Run all scenarios (outputs to .build/scratchpad-dogfood/latest)
make scratchpad-dogfood

# Save metrics JSON, summary, and @2x PNGs to a custom 0700 folder
DOGFOOD_OUT=/tmp/scratchpad-after make scratchpad-dogfood

# Filter specific scenarios or groups (comma- or space-separated)
make scratchpad-dogfood SCENARIOS="D01,D05,E04"
```

Outputs written into `DOGFOOD_OUT`:

| File / Folder | Contents |
| --- | --- |
| `report.json` | Full machine-readable report with every scenario, exact metric name, value, and threshold |
| `summary.txt` | Human-readable PASS/FAIL digest listing any failed metrics |
| `screenshots/*.png` | Real WindowServer-composited `@2x` Retina panel captures |

## Metric Families & Scenario Coverage

Authoritative scenario IDs (`Groups A–F`) and metric thresholds live in
`Sources/SweetMX/Scratchpad/Dogfood/` and emit into `report.json` and
`summary.txt`. Every scenario passes only when all recorded metrics pass.

| Metric Family | What It Enforces |
| --- | --- |
| Retina capture & contrast | Exact `@2x` dimensions (`±2 px`) and rendered WCAG contrast (`>= 4.5:1` content, `>= 3.0:1` placeholder) over light, dark, and busy Liquid Glass backdrops |
| Placeholder & caret fit | Empty placeholder `(dx, dy)` alignment (`<= 0.5 / 1.0 pt`), chrome overflow/overlap (`<= 0.5 pt`), keycap height fit (`<= 22.0 pt`), and caret height across empty lines and unclosed EOF fences (`>= 14.0 pt`) |
| Tasks, checkboxes & lists | Optical checkbox centering & spread (`<= 0.5 pt`), zero horizontal toggle jitter (`<= 0.25 pt`), hanging-indent alignment across depths `0..16` and multi-digit ordered lists (`<= 0.5 pt`), hover/first-mouse clicks, and Undo |
| Fenced code, quotes & links | Hidden raw inactive backticks (`0` visible ticks, plain/closer height `<= 2.0 pt`), card outer gaps (`>= 4.0 pt`) and inner padding, optional language badge clearance (`>= 10 pt`), unbroken blockquote bars, `H1 > H2 > H3 > Body`, collapsed link width (`<= 0.5 pt`), `https`-only links, and 3-line incremental parity |
| Scroll, pasteboard & persistence | Scroll bottom room (`>= 8.0 pt`), scrolled checkbox clicks, `.string`-only copy/paste/drag rejection of HTML/RTF, raw Markdown copy, `0600` persistence, and `.overLimit` / `.corrupt` / `.refusedUnsafe` recovery banners |

Scenario groups (`Groups A–F` under `Sources/SweetMX/Scratchpad/Dogfood/`):

| Group | Focus |
| --- | --- |
| `A` | Empty state, placeholder alignment, min/default/wide chrome fit, dark/light/busy Liquid Glass contrast |
| `B` | Checkboxes, `[]` + Space expansion, `Cmd+Return`, wrapped hanging indents, `AcceptsFirstMouse`, **Clear Done** subtrees + single Undo step |
| `C` | Bullet markers (`-`, `*`, `+`), 1–3-digit ordered lists (6-digit style cache), `Return` continuation, `Tab` / `Shift+Tab` indent |
| `D` | Fenced code active reveal vs collapsed inactive cards, blank/wrapped lines, adjacent/unclosed/`4+`-backtick blocks, closing-fence delete/re-add parity |
| `E` | Headings `H1`–`H3`, continuous blockquote accent bars, inline pills, long-URL link width and unsafe scheme blocking, empty-line carets |
| `F` | Mixed daily notes across `320`–`680 pt` widths, 120-line scroll + click, `.string`-only pasteboard + multi-step Undo/Redo, `0600` reload fidelity, all 3 recovery banners |

## Visual-Inspection Rubric for Retina Screenshots

Inspect every `@2x` PNG in `DOGFOOD_OUT/screenshots/` against this checklist:

1. **Zero raw fence clutter:** Inactive fenced code blocks never show raw
   backtick lines inside cards, empty ghost rows, or overlapping language labels.
2. **Card separation & padding:** Adjacent fenced code cards stay visually
   distinct with crisp `>= 4 pt` gaps and balanced inner padding.
3. **Optical checkbox alignment:** Checkboxes align optically with line-1
   uppercase text on first, middle, wrapped, and EOF lines.
4. **Hanging-indent precision:** Wrapped continuation lines of tasks, bullets,
   and ordered lists align strictly flush under line 1's body text.
5. **Continuous calm blockquotes:** Consecutive quote lines share one smooth
   accent bar matching body line rhythm.
6. **Typographic hierarchy & inline polish:** Headings sit cleanly at line 0,
   inline code pills clear descenders, and collapsed links leave no extra gap.
7. **Chrome fit & Liquid Glass legibility:** Header badge, close button, footer
   keycaps, and **Clear Done** fit cleanly at `320 pt` width in Dark and Light.
8. **Privacy check:** Screenshots show only the controlled backdrop behind the
   panel—never live desktop windows, chats, or user notes.
