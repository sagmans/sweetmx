# AGENTS.md

SweetMX: a macOS 26+ (`Swift 6.2`, Swift 6 mode) launcher (App Search,
Clipboard History, Quick Scratchpad, World Clock, App Uninstall) and optional
multi-display tiling window manager (off by default; configured in
`~/Library/Application Support/SweetMX/window-manager.toml`). Requires full
Xcode 26+ for `make bundle`, `make icons`, `make install`, and
`make profile-trace`.

## Targets

`SweetMX` uses `.defaultIsolation(MainActor.self)`; all other targets are
nonisolated (`SweetMXTests` opts UI/model suites into `@MainActor` explicitly,
and `WMPlatform` keeps Accessibility off the main actor).

| Target | Dependencies | Purpose |
| --- | --- | --- |
| `SweetMX` | `WMCore`, `WMPlatform`, `WMControl` | Shipped menu bar app (`executable` product) |
| `WMCore` | Foundation only | Pure `WMState`, `reduce`, layout math, TOML reader, rules, replay |
| `WMPlatform` | `WMCore`, AppKit | Live AX engine, displays, Carbon hotkeys, `PrivateFileStore`, `Touch`, rescue |
| `WMControl` | Foundation only (`#if DEBUG`) | Control socket wire format (empty in Release) |
| `wm-sim` | `WMCore` | Dev CLI: headless WM scenarios, config/gesture/session checks, fuzzers |
| `wmctl` | `WMControl` | Dev CLI: sends requests to a `#if DEBUG` build over Unix socket |
| `wm-windows` | AppKit | Dev tool: opens test windows for `make wm-live` and `make benchmark-windows` |
| `SweetMXTests` | `SweetMX`, `WMPlatform`, `SnapshotTesting` | Unit, integration, key-routing, a11y, snapshot, and uninstall suites |
| `SweetMXBenchmarks` | `SweetMX`, `WMCore`, `WMPlatform`, `wm-windows` | Release-mode performance gate (`make benchmark`, `make benchmark-windows`) |

`make bundle` (`scripts/bundle-app.sh`) fails if `SweetMX.app` contains any
executable beside `SweetMX`, stripping `wm-sim`, `wmctl`, and `wm-windows`.
`make release-check` (`scripts/check-release-binary.sh`) proves `#if DEBUG`
control-socket and Scratchpad dogfood symbols, strings, and `ScreenCaptureKit`
links are absent from Release builds.

## Navigation Map

| Domain | Codebase | Authoritative Doc |
| --- | --- | --- |
| App, Launcher, Settings & Updates | `Sources/SweetMX/` (core shell, models, settings, `Updates/`, UI, seams) | [README.md](README.md), [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) |
| App Search & Ranking | `Sources/SweetMX/Search/`, `Sources/SweetMX/UI/AppRanking*`, `Sources/SweetMX/Shell/AppRankingWindowController.swift` | [docs/SEARCH-RANKING.md](docs/SEARCH-RANKING.md) |
| Clipboard History | `Sources/SweetMX/Clipboard/`, `Sources/SweetMX/UI/` | [docs/CLIPBOARD.md](docs/CLIPBOARD.md) |
| Quick Scratchpad | `Sources/SweetMX/Scratchpad/` (`Dogfood/` `#if DEBUG`) | [docs/SCRATCHPAD.md](docs/SCRATCHPAD.md), [docs/SCRATCHPAD-DOGFOOD.md](docs/SCRATCHPAD-DOGFOOD.md) |
| World Clock | `Sources/SweetMX/WorldClock/`, `scripts/generate-world-clock-data.py` | [docs/WORLD-CLOCK.md](docs/WORLD-CLOCK.md) |
| App Uninstall | `Sources/SweetMX/Uninstall/`, `Sources/SweetMX/Protocols/`, `Sources/SweetMX/System/` | [docs/UNINSTALL.md](docs/UNINSTALL.md) |
| Window Manager | `Sources/SweetMX/WindowManager/`, `Sources/WMCore/`, `Sources/WMPlatform/`, `Resources/window-manager.example.toml` | [docs/WINDOW-MANAGER.md](docs/WINDOW-MANAGER.md) |
| Testing, Dogfood & Performance | `Tests/`, `scripts/wm-live/`, `scripts/` | [docs/TESTING.md](docs/TESTING.md), [docs/TESTING-AUTHORING.md](docs/TESTING-AUTHORING.md), [docs/WM-TESTING.md](docs/WM-TESTING.md), [docs/PERFORMANCE.md](docs/PERFORMANCE.md) |
| Release & Packaging | `Makefile`, `release.mk`, `packaging/`, `scripts/` | [RELEASE.md](RELEASE.md), [docs/RELEASE-REFERENCE.md](docs/RELEASE-REFERENCE.md) |
| Security & Contributing | `.semgrep-swift.yml`, `.githooks/`, `.github/ISSUE_TEMPLATE/` | [SECURITY.md](SECURITY.md), [CONTRIBUTING.md](CONTRIBUTING.md) |

## Invariants & Sharp Edges

- **Acyclic intra-target DAGs:** Keep leaf types, tokens, and protocol seams
  below orchestrators; `Sources/SweetMX/Uninstall/` stays closure-decoupled via
  `UninstallDependencies` and never imports `Models/`.
- **Security boundaries:** `Sources/WMPlatform/Touch.swift` is the sole
  `dlopen`/`dlsym` site (`MultitouchSupport.framework`).
  `Sources/SweetMX/Scratchpad/ScratchpadTextView+Pasteboard.swift` isolates
  `.string`-only pasteboard/drag overrides, and Scratchpad styling/layout
  collaborators parameterize on `NSTextView`, never `ScratchpadTextView`. Keep
  shared WM logic in `WMCore` so `make duplication` stays clean.
- **Model vs. live verification:** Prove `WMState`/`reduce` changes with
  `.scn`/`.expected` pairs in `Tests/WMScenarios/` and invariants in
  `Sources/WMCore/StateCheck.swift`, not unit tests (read every generated
  `.expected` line before committing). Real-window/AX/restore changes require
  `make wm-live` and `make benchmark-windows` on an unlocked Mac with
  Accessibility permission (report output). Scratchpad rendering/editing changes
  require before/after `make scratchpad-dogfood` runs and `@2x` screenshot
  inspection.
- **Build, release & test contracts:** Keep the two-file `Makefile` +
  `release.mk` layout pinned by `.githooks/pre-commit.d/10-staged-style`; list
  every bundle-affecting input in `RELEASE_INPUTS` (`release.mk`, including
  `scripts/bundle-app.sh` and `scripts/release-env.sh`); keep signing IDs in
  env or git-ignored `.env` (`.env.example`); keep `./scripts/coverage-report.sh
  --badge` `jq`-only. Never raise `benchmarks/baseline.json` limits just to
  pass `make benchmark`; use `make benchmark-baseline` only for intended shifts.
- **Comment freshness:** Explain WHY, not WHAT; update comments in the same
  commit as code changes. Run `make check-comments` (`scripts/check-comments.sh`
  wrapping `scripts/check_comments.py` and `scripts/comment_check/`) for
  headers, doc attachment, `- Parameter` drift, and attribution rules across
  `Package.swift`, `Sources/`, `Tests/` (excl. `__Snapshots__/`), `scripts/`,
  `.githooks/pre-commit.d/`, and `.githooks/pre-push.d/`; see
  [CONTRIBUTING.md](CONTRIBUTING.md#comments).
- **Shared hook template:** Do not modify generic shared files in
  `.githooks/` (top-level hook scripts and `.githooks/lib/`) or
  `scripts/setup-hooks` for repo-specific checks; add repo checks under
  `.githooks/<hook>.d/`.

## Verification & Commands

| Task | Command | Notes |
| --- | --- | --- |
| Enable hooks (once/clone) | `make hooks` | Sets `core.hooksPath=.githooks`; warns on missing tools |
| Build / bundle / install | `make build`, `make bundle`, `make install` | `bundle`/`install` require Xcode + optional `make local-signing` |
| Focused XCTest | `swift build && swift test --filter <Name>` | Faster iteration than `make test` |
| Full suite | `make test` | Runs `python-policy`, `swift test`, and `scripts/wm-scenarios.sh` |
| WM scenarios / live | `make wm-scenarios`, `make wm-live` | `wm-live` needs unlocked screen + Accessibility |
| Scratchpad dogfood | `make scratchpad-dogfood` | Isolated `#if DEBUG` run; needs Retina display + Screen Recording |
| Release binary check | `make release-check` | Fails if `#if DEBUG` control or dogfood symbols ship |
| Performance gate | `make benchmark`, `make benchmark-windows` | `benchmark-windows` adds real-window timing |
| Style & script checks | `make format`, `make format-check`, `make lint`, `make lint-scripts`, `make check-comments`, `make check-legacy-names`, `make cask-check` | Cover `Package.swift`, `Sources/`, `Tests/`, `scripts/wm-live/probe.swift`, scripts, hooks, comments, legacy names, and cask template |
| Dependency, SAST & duplication | `make audit-swift-dependencies`, `make swift-sast`, `make duplication` | Advisory lookup, `.semgrep-swift.yml`, production duplication |

## Git Hooks & Tool Pins

SweetMX has no hosted CI; `.githooks/` is the sole gate (macOS-only, fails
closed on non-macOS hosts or missing/unpinned tools; never use `--no-verify`).
Enable once per clone with `make hooks` (`scripts/setup-hooks` warns on missing
scanners listed in `.githooks/lib/checks`):

- **`pre-commit` / `pre-merge-commit`:** Generic secret, whitespace/conflict,
  and Markdown checks, plus `.githooks/<hook>.d/10-staged-style` (runs
  `scripts/check-legacy-names.sh`, `make format-check lint`,
  `scripts/lint-scripts.sh`, and `scripts/check-comments.sh` against one staged
  index snapshot).
- **`prepare-commit-msg` / `commit-msg`:** Injects `Signed-off-by`; enforces
  Conventional subject, WHY body, and DCO ([.githooks/GIT_CONVENTION.md](.githooks/GIT_CONVENTION.md)).
- **`pre-push`:** Per-commit verification (signature, DCO, message, secret scan),
  followed on each pushed tip by generic workflow/dependency/SAST/complexity
  checks and `.githooks/pre-push.d/10-swift-test` (`format-check`, `lint`,
  `lint-scripts`, `check-comments`, `check-legacy-names`, `cask-check`,
  `audit-swift-dependencies`, `swift-sast`, `duplication`, `swift build`,
  `make test release-check benchmark`).
- **Tool pin sync:** Keep `mise.toml` tool pins synced with `--minversion` in
  `.swiftformat` and `swiftlint_version` in `.swiftlint.yml`; pin checks
  require `uv`-managed Python `>=3.11` (offline TOML parsing), `brew`
  (`cask-check`), full Xcode, and `coreutils` (`timeout`).
