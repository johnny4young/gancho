import Foundation
import Synchronization

/// Tracks overlapping in-process `.drain.lock` ownership edges so waiters
/// resume only after the last overlapping drainer reports release.
public final class DrainLockSignal: Sendable {
    private struct State {
        var heldCount = 0
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    public init() {}

    public func setHeld(_ held: Bool) {
        let waiters = state.withLock { current -> [CheckedContinuation<Void, Never>] in
            if held {
                current.heldCount += 1
                return []
            }
            current.heldCount = max(0, current.heldCount - 1)
            guard current.heldCount == 0 else { return [] }
            let pending = current.waiters
            current.waiters.removeAll()
            return pending
        }
        for waiter in waiters { waiter.resume() }
    }

    public func waitUntilReleased() async {
        await withCheckedContinuation { continuation in
            let resumeNow = state.withLock { current -> Bool in
                guard current.heldCount > 0 else { return true }
                current.waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }
}
