import Foundation

/// Serializes inbox drains within a process (via `running`) and across
/// processes (via `SharedInbox.DrainLock` scoped strictly to each commit).
public actor SharedInboxDrainer {
    public enum CommitDisposition: Sendable {
        case acknowledge
        case deferDelivery
    }

    public struct Report: Sendable, Equatable {
        public var acknowledged = 0
        public var failed = 0
        public var poisoned = 0
        public var deferred = 0
        public var undeletable = 0
        public var isBusy = false
        public var lockedByOtherProcess = false

        public init(
            acknowledged: Int = 0, failed: Int = 0, poisoned: Int = 0, deferred: Int = 0,
            undeletable: Int = 0, isBusy: Bool = false, lockedByOtherProcess: Bool = false
        ) {
            self.acknowledged = acknowledged
            self.failed = failed
            self.poisoned = poisoned
            self.deferred = deferred
            self.undeletable = undeletable
            self.isBusy = isBusy
            self.lockedByOtherProcess = lockedByOtherProcess
        }

        public mutating func accumulate(_ next: Report) {
            acknowledged += next.acknowledged
            failed += next.failed
            poisoned += next.poisoned
            deferred += next.deferred
            undeletable += next.undeletable
            isBusy = next.isBusy
            lockedByOtherProcess = next.lockedByOtherProcess
        }
    }

    private var running = false
    private var rerunRequested = false
    private let batchSize: Int
    private let maxDeliveries: Int?
    private let maxFailedCommits: Int?
    private let timeBudget: Duration?
    private let maxFileBytes: Int?
    private let order: SharedInbox.ScanOrder

    public init(
        batchSize: Int = 8,
        maxDeliveries: Int? = nil,
        maxFailedCommits: Int? = nil,
        timeBudget: Duration? = nil,
        maxFileBytes: Int? = nil,
        order: SharedInbox.ScanOrder = .oldestFirst
    ) {
        self.batchSize = batchSize
        self.maxDeliveries = maxDeliveries
        self.maxFailedCommits = maxFailedCommits
        self.timeBudget = timeBudget
        self.maxFileBytes = maxFileBytes
        self.order = order
    }

    /// Convenience overload where returning normally acknowledges the delivery.
    public func drain(
        _ inbox: SharedInbox,
        commit: @Sendable (SharedInbox.Delivery) async throws -> Void
    ) async throws -> Report {
        try await drain(
            inbox,
            commit: { delivery in
                try await commit(delivery)
                return .acknowledge
            })
    }

    /// A call that arrives mid-drain returns `isBusy` and makes the running
    /// drain sweep again, so a deposit after its scan is not left for later.
    public func drain(
        _ inbox: SharedInbox,
        onLockChange: (@Sendable (Bool) -> Void)? = nil,
        commit: @Sendable (SharedInbox.Delivery) async throws -> CommitDisposition,
        afterUnlock: (@Sendable (SharedInbox.Delivery) async -> Void)? = nil
    ) async throws -> Report {
        guard !running else {
            rerunRequested = true
            return Report(isBusy: true)
        }
        guard inbox.directoryExists(), maxDeliveries != 0 else { return Report() }
        running = true
        defer { running = false }
        let deadline = timeBudget.map { ContinuousClock.now + $0 }
        var report = Report()
        repeat {
            rerunRequested = false
            let shouldContinue = try await sweep(
                inbox, deadline: deadline, onLockChange: onLockChange,
                commit: commit, afterUnlock: afterUnlock, into: &report)
            guard shouldContinue else { break }
        } while rerunRequested && !reachedLimit(report, deadline: deadline)
        return report
    }

    private func reachedLimit(_ report: Report, deadline: ContinuousClock.Instant?) -> Bool {
        if let maxDeliveries, report.acknowledged >= maxDeliveries { return true }
        if let maxFailedCommits, report.failed >= maxFailedCommits { return true }
        if let deadline, ContinuousClock.now >= deadline { return true }
        return false
    }

    /// False when cancelled, locked by another process, or a budget is hit.
    private func sweep(
        _ inbox: SharedInbox,
        deadline: ContinuousClock.Instant?,
        onLockChange: (@Sendable (Bool) -> Void)?,
        commit: @Sendable (SharedInbox.Delivery) async throws -> CommitDisposition,
        afterUnlock: (@Sendable (SharedInbox.Delivery) async -> Void)?,
        into report: inout Report
    ) async throws -> Bool {
        var cursor: SharedInbox.Cursor?
        repeat {
            try Task.checkCancellation()
            if reachedLimit(report, deadline: deadline) { return false }
            let limit =
                maxDeliveries.map { max(1, min(batchSize, $0 - report.acknowledged)) } ?? batchSize
            let read = try inbox.readPending(
                after: cursor, limit: limit, order: order, maxFileBytes: maxFileBytes)
            cursor = read.nextCursor
            report.poisoned += read.poisoned
            report.deferred += read.deferred
            report.undeletable += read.undeletable
            for delivery in read.deliveries {
                guard !Task.isCancelled, !reachedLimit(report, deadline: deadline) else {
                    return false
                }
                let ok = try await process(
                    delivery, in: inbox, onLockChange: onLockChange,
                    commit: commit, afterUnlock: afterUnlock, into: &report)
                guard ok else { return false }
            }
        } while cursor != nil
        return true
    }

    private func process(
        _ delivery: SharedInbox.Delivery,
        in inbox: SharedInbox,
        onLockChange: (@Sendable (Bool) -> Void)?,
        commit: @Sendable (SharedInbox.Delivery) async throws -> CommitDisposition,
        afterUnlock: (@Sendable (SharedInbox.Delivery) async -> Void)?,
        into report: inout Report
    ) async throws -> Bool {
        let disposition: CommitDisposition
        do {
            let lock = try inbox.acquireDrainLock()
            onLockChange?(true)
            let commitResult: Result<CommitDisposition, any Error>
            do {
                commitResult = .success(try await commit(delivery))
            } catch {
                commitResult = .failure(error)
            }
            _ = consume lock
            onLockChange?(false)
            switch commitResult {
            case .success(let value):
                disposition = value
            case .failure:
                guard !Task.isCancelled else { return false }
                report.failed += 1
                return true
            }
        } catch SharedInbox.DrainLockError.contended {
            report.lockedByOtherProcess = true
            return false
        }
        switch disposition {
        case .deferDelivery:
            report.deferred += 1
        case .acknowledge:
            guard !Task.isCancelled else { return false }
            if let afterUnlock {
                await afterUnlock(delivery)
                guard !Task.isCancelled else { return false }
            }
            do {
                try inbox.acknowledge(delivery)
                report.acknowledged += 1
            } catch { report.undeletable += 1 }
        }
        return true
    }
}
