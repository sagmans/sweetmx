// Thread-safe `FinderTrashProtocol` double isolating uninstall tests from Finder automation.

import Foundation
@testable import SweetMX

/// Scriptable FinderTrashProtocol so tests never drive the real Finder.
///
/// `@unchecked Sendable` is safe because every mutable property is read and written under `stateLock`.
final nonisolated class MockFinderTrash: FinderTrashProtocol, @unchecked Sendable {
    private let stateLock = NSLock()
    private var outcomes: [String: FinderTrashOutcome] = [:]
    private var _defaultOutcome: FinderTrashOutcome = .moved
    private var requested: [(url: URL, timeout: Duration)] = []
    private var _onMove: (@Sendable (URL, FinderTrashOutcome) -> Void)?

    /// Optional side effect run after `moveToTrash` releases `stateLock`, so hooks that mutate
    /// another locked mock or re-enter `MockFinderTrash` cannot deadlock.
    var onMove: (@Sendable (URL, FinderTrashOutcome) -> Void)? {
        get { stateLock.withLock { _onMove } }
        set { stateLock.withLock { _onMove = newValue } }
    }

    /// Outcome for an item that has no scripted outcome.
    var defaultOutcome: FinderTrashOutcome {
        get { stateLock.withLock { _defaultOutcome } }
        set { stateLock.withLock { _defaultOutcome = newValue } }
    }

    func setOutcome(_ outcome: FinderTrashOutcome, for url: URL) {
        stateLock.withLock { outcomes[url.path] = outcome }
    }

    var moveToTrashCalls: [(url: URL, timeout: Duration)] {
        stateLock.withLock { requested }
    }

    func moveToTrash(_ url: URL, timeout: Duration) async -> FinderTrashOutcome {
        let (outcome, hook): (FinderTrashOutcome, (@Sendable (URL, FinderTrashOutcome) -> Void)?) = stateLock.withLock {
            requested.append((url: url, timeout: timeout))
            return (outcomes[url.path] ?? _defaultOutcome, _onMove)
        }
        hook?(url, outcome)
        return outcome
    }
}
