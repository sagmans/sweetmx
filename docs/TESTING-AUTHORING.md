# Testing Authoring Guide

Conventions for dependency seams, thread-safe mocks, shared fixtures, and
snapshot testing in `Tests/SweetMXTests/`. For running suites and Git hooks,
see [TESTING.md](TESTING.md).

## Dependency Injection

Side-effecting macOS dependencies sit behind narrow protocol seams:

1. **Protocol** in `Sources/SweetMX/Protocols/`
2. **Production adapter** in `Sources/SweetMX/System/` (`System*`)
3. **Test double** in `Tests/SweetMXTests/Mocks/` (`Mock*`)

Components accept protocol seams in their initializers with production defaults—see
`ApplicationIndexer.init(fileSystem:scanSynchronously:)` in
[ApplicationIndexer.swift](../Sources/SweetMX/Search/ApplicationIndexer.swift)
for the canonical pattern.

## Thread-Safe Mocks (`Mutex<State>`)

Production code accesses filesystem and workspace seams from background queues
and `@concurrent` tasks. When a mock is accessed off the main actor:

- Store scripted state and spy call logs inside one Swift 6.2 `Mutex<State>`
  (`import Synchronization`) and conform to `Sendable`—follow
  [MockFileSystem.swift](../Tests/SweetMXTests/Mocks/MockFileSystem.swift)
  (using `@dynamicMemberLookup` for concise test setup like
  `mockFileSystem.existingFiles[path] = true`).
- Run injectable race hooks (such as `onTrashItem`, `onCopyItem`, or
  `MockFinderTrash.onMove`) **after** releasing the lock so concurrent TOCTOU
  tests never deadlock.

Prefer creating fresh mocks per test in `setUp()` over mutating shared
singletons or maintaining manual reset helpers that drift.

## Shared Test Fixtures

Reuse the builders in `Tests/SweetMXTests/Fixtures/` and environment helpers in
`Tests/SweetMXTests/Mocks/`:

| Helper | Purpose |
| --- | --- |
| `Fixtures/AppDirectoryFixture.swift` | Scripts standard scan roots (`/Applications`, `/System/Applications`, user `Applications`) on `MockFileSystem` |
| `Fixtures/ClipboardTestFixture.swift` | Pairs `MockPasteboard`, `MockFileSystem`, and synchronous polling helpers without `RunLoop` sleeps |
| `Fixtures/SnapshotTestHarness.swift` | Shared light/dark sRGB `NSWindow` hosting, layout settling, and `RECORD_SNAPSHOTS` helper |
| `Fixtures/UninstallTestFixtures.swift` | `Info.plist`, Homebrew Caskroom receipt, and scanner harness builders |
| `Fixtures/UninstallSheetFixture.swift` | Scripted Mac fixture shared across uninstall sheet tests and snapshots |
| `Mocks/IsolatedPreferences.swift` | Throwaway per-test `UserDefaults` suite removed in `isolated deinit` |
| `Mocks/OverlayScrollBars.swift` | Pins volatile `AppleShowScrollBars` to `WhenScrolling` in test processes |

## Writing New Unit Tests

- Place `{Component}Tests.swift` in `Tests/SweetMXTests/`, keeping suites well
  under 450 lines (split by concern when needed).
- `SweetMXTests` disables default main-actor isolation in `Package.swift`
  because `XCTestCase` initializers are nonisolated; mark UI/model test classes
  `@MainActor` explicitly.
- Follow the setup/assertion style in
  [ApplicationIndexerTests.swift](../Tests/SweetMXTests/ApplicationIndexerTests.swift).
- Always cover empty inputs, corrupt/missing data, error propagation, security
  refusals (symlinks, unsafe permissions, bad URL schemes), and boundary sizes.
- Prefer deterministic synchronous hooks (for example, `ClipboardTestFixture`
  direct polling or injected short timeouts on `UninstallExecutor`) over
  `RunLoop.current.run(until:)` sleeps.
- Pure `WMCore` model changes belong in `Tests/WMScenarios/` rather than unit
  tests (see [WM-TESTING.md](WM-TESTING.md)).

## Snapshot Testing

SweetMX uses
[swift-snapshot-testing](https://github.com/pointfreeco/swift-snapshot-testing)
via [SnapshotTestHarness.swift](../Tests/SweetMXTests/Fixtures/SnapshotTestHarness.swift)
to verify light and dark appearances on macOS 26+:

1. Callers (`SnapshotTests`, `UninstallSheetSnapshotTests`) pin
   `OverlayScrollBars.pin()` in class `setUp()` and pass
   `.environment(\.launcherSnapshotMode, true)` so glass surfaces render with
   a deterministic opaque background (`DesignTokens.Palette.snapshotSurface`).
2. `SnapshotTestHarness.hostWindow` hosts the SwiftUI view at fixed panel width
   in an sRGB borderless `NSWindow` for `.light` and `.dark`.
3. `waitForStableImage` calls `layoutSubtreeIfNeeded()` until three consecutive
   TIFF captures match before comparing.
4. Both suites skip when `CI=true`.

Reference images bind to test class and method names; never rename
`SnapshotTests` or `UninstallSheetSnapshotTests` without moving:

- `Tests/SweetMXTests/__Snapshots__/SnapshotTests/{testMethodName}.{light|dark}.png`
- `Tests/SweetMXTests/__Snapshots__/UninstallSheetSnapshotTests/{testMethodName}.{light|dark}.png`

### Updating Snapshots

Re-record only filtered tests on macOS 26+ after deliberate UI changes, inspect
every PNG diff for layout and zero personal data, then re-run without
`RECORD_SNAPSHOTS`:

```bash
RECORD_SNAPSHOTS=1 swift test --filter SnapshotTests
swift test --filter SnapshotTests
```
