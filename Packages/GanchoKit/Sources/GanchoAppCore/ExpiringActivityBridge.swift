import Dispatch
import Foundation
import Synchronization

public protocol ExpiringActivityRunning: Sendable {
    func performExpiringActivity(
        withReason reason: String,
        using block: @escaping @Sendable (Bool) -> Void
    )
}

public struct ProcessInfoExpiringActivityRunner: ExpiringActivityRunning {
    public init() {}

    public func performExpiringActivity(
        withReason reason: String,
        using block: @escaping @Sendable (Bool) -> Void
    ) {
        #if os(iOS)
            ProcessInfo.processInfo.performExpiringActivity(withReason: reason, using: block)
        #else
            block(false)
        #endif
    }
}

public enum ExpiringActivityResult<T: Sendable>: Sendable {
    case completed(T)
    case unavailable
}

extension ExpiringActivityResult: Equatable where T: Equatable {}

/// Bridges synchronous `ProcessInfo.performExpiringActivity` to async Swift
/// tasks so the OS assertion stays alive until the async body returns, while
/// ensuring the continuation resumes exactly once on every interleaving.
public final class ExpiringActivityBridge: Sendable {
    private let runner: any ExpiringActivityRunning

    public init(runner: any ExpiringActivityRunning = ProcessInfoExpiringActivityRunner()) {
        self.runner = runner
    }

    public func run<T: Sendable>(
        reason: String,
        operation: @escaping @Sendable () async -> T
    ) async -> ExpiringActivityResult<T> {
        await withCheckedContinuation { continuation in
            let box = StateBox<T>(continuation: continuation)
            DispatchQueue.global(qos: .userInitiated).async { [runner] in
                runner.performExpiringActivity(withReason: reason) { expired in
                    Self.handleCallback(expired: expired, box: box, operation: operation)
                }
            }
        }
    }

    private struct State<T: Sendable>: Sendable {
        var task: Task<Void, Never>?
        var started = false
        var finished = false
        var continuation: CheckedContinuation<ExpiringActivityResult<T>, Never>?
    }

    private final class StateBox<T: Sendable>: Sendable {
        let mutex: Mutex<State<T>>

        init(continuation: CheckedContinuation<ExpiringActivityResult<T>, Never>) {
            mutex = Mutex(State(continuation: continuation))
        }
    }

    private static func handleCallback<T: Sendable>(
        expired: Bool,
        box: StateBox<T>,
        operation: @escaping @Sendable () async -> T
    ) {
        if expired {
            let action:
                (Task<Void, Never>?, CheckedContinuation<ExpiringActivityResult<T>, Never>?) =
                    box.mutex.withLock { current in
                        if current.started {
                            return (current.task, nil)
                        }
                        guard !current.finished else { return (nil, nil) }
                        current.finished = true
                        let continuation = current.continuation
                        current.continuation = nil
                        return (nil, continuation)
                    }
            action.0?.cancel()
            action.1?.resume(returning: .unavailable)
            return
        }

        let shouldStart = box.mutex.withLock { current -> Bool in
            guard !current.started, !current.finished else { return false }
            current.started = true
            return true
        }
        guard shouldStart else { return }

        let semaphore = DispatchSemaphore(value: 0)
        let task = Task {
            let value = await operation()
            let continuation = box.mutex.withLock {
                current -> CheckedContinuation<
                    ExpiringActivityResult<T>, Never
                >? in
                guard !current.finished else { return nil }
                current.finished = true
                let next = current.continuation
                current.continuation = nil
                return next
            }
            continuation?.resume(returning: .completed(value))
            semaphore.signal()
        }
        box.mutex.withLock { $0.task = task }
        semaphore.wait()
    }
}
