// Timeout race helper for callback-based system APIs that lack native async cancellation.
//
// Uses `TimeoutCancelToken` to let late background work skip side effects and `OnceContinuation`
// under default `MainActor` isolation to guarantee single resumption.

import Synchronization

/// Thread-safe cancellation flag passed to background work items raced against a timeout.
final nonisolated class TimeoutCancelToken: Sendable {
    private let cancelled = Atomic<Bool>(false)

    /// Advisory cancellation state; `.relaxed` suffices because this one-way flag gates skipped
    /// side effects rather than synchronizing payload memory.
    var isCancelled: Bool {
        cancelled.load(ordering: .relaxed)
    }

    /// Marks the raced operation as timed out so queued work can abort before committing side effects.
    func cancel() {
        cancelled.store(true, ordering: .relaxed)
    }
}

/// Resolves a single continuation at most once between an asynchronous callback and a timeout.
///
/// Relies on the target's default `MainActor` isolation so timeout and callback resolutions serialize
/// without trapping on a double `CheckedContinuation.resume`.
private final class OnceContinuation<Value: Sendable> {
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = continuation
    }

    func resolve(_ value: Value) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

/// Races a callback-based operation against `duration`, returning `onTimeout` and invoking
/// `onCancel` if the timeout wins so queued background work can skip stale side effects.
func withCallbackTimeout<Value: Sendable>(
    for duration: Duration,
    onTimeout: Value,
    onCancel: @escaping @MainActor () -> Void = {},
    start: (@escaping @MainActor (Value) -> Void) -> Void
) async -> Value {
    var timer: Task<Void, Never>?
    let value = await withCheckedContinuation { (continuation: CheckedContinuation<Value, Never>) in
        let once = OnceContinuation(continuation)
        timer = Task {
            do {
                try await Task.sleep(for: duration)
            } catch {
                // Cancelled because the callback completed first; nothing left to time out.
                return
            }
            onCancel()
            once.resolve(onTimeout)
        }
        start { result in
            once.resolve(result)
        }
    }
    timer?.cancel()
    return value
}
