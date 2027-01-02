/// Runs restores, merges and imports one at a time. Each one may change the
/// history limit and put it back on failure, so an overlapping one would plan
/// under, or keep, a limit that is about to go away.
@MainActor
public final class RestoreQueue {
    private var last: Task<Void, Never>?

    public init() {}

    /// Waits for earlier work, then runs `work`. A nested call never returns.
    public func run<T>(_ work: () async throws -> T) async rethrows -> T {
        let previous = last
        let (finished, signal) = AsyncStream<Void>.makeStream()
        last = Task { for await _ in finished {} }
        defer { signal.finish() }
        await previous?.value
        return try await work()
    }
}
