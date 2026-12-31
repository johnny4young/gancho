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
    private let beforeTaskStore: (@Sendable () -> Void)?

    public init(runner: any ExpiringActivityRunning = ProcessInfoExpiringActivityRunner()) {
        self.runner = runner
        self.beforeTaskStore = nil
    }

    init(
        runner: any ExpiringActivityRunning,
        beforeTaskStore: (@Sendable () -> Void)?
    ) {
        self.runner = runner
        self.beforeTaskStore = beforeTaskStore
    }

    public func run<T: Sendable>(
        reason: String,
        operation: @escaping @Sendable () async -> T
    ) async -> ExpiringActivityResult<T> {
        let box = StateBox<T>()
        let beforeTaskStore = self.beforeTaskStore
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let action = box.mutex.withLock { current -> InstallAction in
                    if current.expired {
                        guard !current.finished else { return .skip }
                        current.finished = true
                        return .resumeUnavailable
                    }
                    current.continuation = continuation
                    return .start
                }
                switch action {
                case .resumeUnavailable:
                    continuation.resume(returning: .unavailable)
                case .skip:
                    break
                case .start:
                    DispatchQueue.global(qos: .userInitiated).async { [runner] in
                        runner.performExpiringActivity(withReason: reason) { expired in
                            Self.handleCallback(
                                expired: expired,
                                box: box,
                                beforeTaskStore: beforeTaskStore,
                                operation: operation)
                        }
                    }
                }
            }
        } onCancel: {
            Self.handleExpiration(box: box)
        }
    }

    private enum InstallAction {
        case start
        case resumeUnavailable
        case skip
    }

    private struct State<T: Sendable>: Sendable {
        var task: Task<Void, Never>?
        var started = false
        var expired = false
        var finished = false
        var continuation: CheckedContinuation<ExpiringActivityResult<T>, Never>?
    }

    private final class StateBox<T: Sendable>: Sendable {
        let mutex = Mutex(State<T>())
    }

    private static func handleExpiration<T: Sendable>(box: StateBox<T>) {
        let action: (Task<Void, Never>?, CheckedContinuation<ExpiringActivityResult<T>, Never>?) =
            box.mutex.withLock { current in
                current.expired = true
                guard !current.finished else { return (nil, nil) }
                if current.started {
                    return (current.task, nil)
                }
                guard let continuation = current.continuation else { return (nil, nil) }
                current.finished = true
                current.continuation = nil
                return (nil, continuation)
            }
        action.0?.cancel()
        action.1?.resume(returning: .unavailable)
    }

    private static func handleCallback<T: Sendable>(
        expired: Bool,
        box: StateBox<T>,
        beforeTaskStore: (@Sendable () -> Void)?,
        operation: @escaping @Sendable () async -> T
    ) {
        if expired {
            handleExpiration(box: box)
            return
        }

        let shouldStart = box.mutex.withLock { current -> Bool in
            guard !current.started, !current.expired, !current.finished else { return false }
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
        beforeTaskStore?()
        let shouldCancel = box.mutex.withLock { current -> Bool in
            current.task = task
            return current.expired
        }
        if shouldCancel {
            task.cancel()
        }
        semaphore.wait()
    }
}
