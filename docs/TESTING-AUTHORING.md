# Testing Authoring Guide

This guide explains SweetMX's dependency injection seams, thread-safe mock
architecture, shared test fixtures, and snapshot testing conventions for adding
or updating tests. For running suites and hooks, see [TESTING.md](TESTING.md).

## Contents

- [Dependency Injection](#dependency-injection)
- [Thread-Safe Mocks (`Mutex<State>`)](#thread-safe-mocks-mutexstate)
- [Shared Test Fixtures](#shared-test-fixtures)
- [Writing New Unit Tests](#writing-new-unit-tests)
- [Writing New Mocks](#writing-new-mocks)
- [Snapshot Testing](#snapshot-testing)
- [Best Practices](#best-practices)

---

## Dependency Injection

Every side-effecting macOS dependency sits behind a narrow protocol seam:

1. **Protocol** in `Sources/SweetMX/Protocols/`
2. **Production adapter** in `Sources/SweetMX/System/`
3. **Test double** in `Tests/SweetMXTests/Mocks/`

Components accept protocol seams in their initializer with production defaults:

```swift
final class ApplicationIndexer {
    private let fileSystem: FileSystemProtocol

    init(fileSystem: FileSystemProtocol = SystemFileManager()) {
        self.fileSystem = fileSystem
    }
}

// In tests:
let mockFileSystem = MockFileSystem()
let indexer = ApplicationIndexer(fileSystem: mockFileSystem)
```

Available seams: `FileSystemProtocol`, `PasteboardProtocol`,
`WorkspaceProtocol`, `CodeIdentityProtocol`, `FinderTrashProtocol`, and
`EventSourceProtocol`.

---

## Thread-Safe Mocks (`Mutex<State>`)

Production code calls file-system and workspace seams from background queues
and `@concurrent` tasks. `Tests/SweetMXTests/Mocks/MockFileSystem.swift` stores
all scripted filesystem state and spy invocation arrays inside a single Swift
6.2 `Mutex<State>` (`import Synchronization`) with `@dynamicMemberLookup`:

```swift
@dynamicMemberLookup
final nonisolated class MockFileSystem: FileSystemProtocol, Sendable {
    struct State: Sendable {
        var mockHomeDirectory = URL(fileURLWithPath: "/Users/testuser")
        var existingFiles: [String: Bool] = [:]
        var directoryContents: [URL: [URL]] = [:]
        var trashItemResults: [String: Result<URL?, any Error>] = [:]
        var onTrashItem: (@Sendable (URL) -> Void)?
        var onCopyItem: (@Sendable (URL, URL) throws -> Void)?
        var fileExistsAtPathCalls: [String] = []
        // ...
    }
}
```

Why this pattern matters:

- **Atomic compound operations:** multi-step reads and writes execute under one
  lock acquisition with no torn state between checks and mutations.
- **No lock-order traps on hooks:** `onTrashItem` and `onCopyItem` run after
  releasing the mutex, so tests can simulate concurrent TOCTOU races or copy
  anomalies without deadlocking or writing forwarding proxies.
- **Concise ergonomics:** `@dynamicMemberLookup` lets tests read and write
  properties directly (such as `mockFileSystem.existingFiles[path] = true`)
  while remaining strictly `Sendable`.

---

## Shared Test Fixtures

Avoid duplicating filesystem scaffolding across suites. Reuse the shared
builders in `Tests/SweetMXTests/Fixtures/`:

| Fixture | Purpose | Used By |
| --- | --- | --- |
| `AppDirectoryFixture.swift` | Scripts standard scan roots (`/Applications`, `/System/Applications`, user `Applications`) and `.app` bundles on `MockFileSystem` | `ApplicationIndexerTests`, `SearchFlowIntegrationTests`, `LauncherModelTests` |
| `ClipboardTestFixture.swift` | Pairs `MockPasteboard`, `MockFileSystem`, and synchronous polling helpers so clipboard tests stay deterministic without `RunLoop` sleeps | `ClipboardManagerTests`, `ClipboardManagerPersistenceAndSearchTests`, `ClipboardFlowIntegrationTests` |
| `SnapshotTestHarness.swift` | Shared light/dark sRGB hosting, view settling, and `RECORD_SNAPSHOTS` recording helper | `SnapshotTests`, `UninstallSheetSnapshotTests` |
| `UninstallTestFixtures.swift` | Shared `Info.plist`, Homebrew Caskroom receipt, and harness builders | `RelatedItemScanner*Tests`, `UninstallExecutor*Tests`, `UninstallSheetFixture` |
| `UninstallSheetFixture.swift` | Scripted Mac fixture used across uninstall sheet tests and snapshots | `UninstallSheetModelTests`, `UninstallSheetExecutionTests`, `UninstallSheetSnapshotTests` |

---

## Writing New Unit Tests

### 1. Create the Test File

Add `{Component}Tests.swift` under `Tests/SweetMXTests/` (split large suites by
axis so every test file stays well below 450 lines):

```swift
import XCTest
@testable import SweetMX

@MainActor
final class MyComponentTests: XCTestCase {
    private var mockFileSystem: MockFileSystem!
    private var component: MyComponent!

    override func setUp() {
        super.setUp()
        mockFileSystem = MockFileSystem()
        component = MyComponent(fileSystem: mockFileSystem)
    }

    override func tearDown() {
        component = nil
        mockFileSystem = nil
        super.tearDown()
    }
}
```

### 2. Script State and Verify Outcomes

```swift
func testFindsApplications() {
    let appsDir = URL(fileURLWithPath: "/Applications")
    let safari = appsDir.appendingPathComponent("Safari.app")
    mockFileSystem.addDirectory(at: appsDir, contents: [safari])
    mockFileSystem.existingFiles[safari.path] = true

    let result = component.scan()

    XCTAssertEqual(result.count, 1)
    XCTAssertEqual(result.first?.name, "Safari")
    XCTAssertTrue(mockFileSystem.fileExistsAtPathCalls.contains(safari.path))
}
```

Always cover empty inputs, missing or corrupt data, error paths, security
refusals (symlinks, unsafe permissions, bad schemes), and boundary sizes.

---

## Writing New Mocks

Add `Mock{Component}.swift` under `Tests/SweetMXTests/Mocks/`. For any mock
accessed off the main actor, wrap mutable configuration and call logs in
`Mutex<State>` and conform to `Sendable`:

```swift
import Foundation
@testable import SweetMX
import Synchronization

final nonisolated class MockNewService: NewServiceProtocol, Sendable {
    struct State: Sendable {
        var mockData: Data?
        var getDataError: (any Error)?
        var getDataCalls = 0
    }

    private let state = Mutex(State())

    func getData() throws -> Data? {
        try state.withLock { state in
            state.getDataCalls += 1
            if let error = state.getDataError {
                throw error
            }
            return state.mockData
        }
    }
}
```

Prefer creating a fresh mock per test in `setUp()` over mutating shared
singletons or maintaining manual reset methods that drift out of date.

---

## Snapshot Testing

SweetMX uses
[swift-snapshot-testing](https://github.com/pointfreeco/swift-snapshot-testing)
through `Tests/SweetMXTests/Fixtures/SnapshotTestHarness.swift` to verify both
light and dark appearances.

### How It Works

1. Each test hosts the SwiftUI view at its fixed panel size in sRGB via
   `SnapshotTestHarness` for both `.light` and `.dark`.
2. The harness sets `launcherSnapshotMode` so glass surfaces render with a
   deterministic opaque background instead of sampling live desktop wallpaper.
3. Snapshot suites run on macOS 26+ and skip when `CI` is `true`.

Reference images are bound to the test file and class names by
`swift-snapshot-testing`—never rename `SnapshotTests` or
`UninstallSheetSnapshotTests` without migrating their folders:

```text
Tests/SweetMXTests/__Snapshots__/SnapshotTests/{testMethodName}.{light|dark}.png
Tests/SweetMXTests/__Snapshots__/UninstallSheetSnapshotTests/{testMethodName}.{light|dark}.png
```

### Updating Snapshots

Set `RECORD_SNAPSHOTS=1` (or `true`) to re-record only the filtered tests on
your development Mac:

```bash
RECORD_SNAPSHOTS=1 swift test --filter SnapshotTests
```

1. Run the recording command for the intended filter.
2. Open every changed PNG to verify layout, contrast, and absence of real paths
   or personal data.
3. Re-run `swift test --filter SnapshotTests` without `RECORD_SNAPSHOTS` and
   confirm it passes.
4. Commit the updated PNGs with the code change that produced them.

---

## Best Practices

- **Fast feedback:** run `swift build` before `swift test`; use `--filter`
  during iteration and `make test` before committing.
- **Descriptive naming:** use `test{Scenario}_{ExpectedBehavior}` and keep one
  behavioral assertion concept per test.
- **Deterministic timing:** prefer synchronous test hooks (such as
  `ClipboardTestFixture`'s polling helper or injected short timeouts on
  `UninstallExecutor`) over `RunLoop.current.run(until:)` sleeps.
- **Pure model changes:** test `WMCore` changes via `Tests/WMScenarios/` rather
  than unit tests (see [WM-TESTING.md](WM-TESTING.md)).
- **Snapshot hygiene:** always settle layout through `SnapshotTestHarness`
  (`layoutSubtreeIfNeeded()`) and inspect every image diff before committing.
