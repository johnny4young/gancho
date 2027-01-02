/// Runs one list read at a time: a newer one cancels the one before it, so typing
/// does not pile up searches whose answers are dropped.
@MainActor final class LatestRead<Value: Sendable> {
    private var task: Task<Value, Never>?

    func cancel() { task?.cancel() }

    func run(_ read: @escaping @MainActor () async -> Value) async -> Value {
        cancel()
        let task = Task { await read() }
        self.task = task
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }
}
