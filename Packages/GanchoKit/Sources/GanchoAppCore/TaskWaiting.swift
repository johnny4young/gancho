extension Task where Success == Void, Failure == Never {
    /// Waits for the task, or until the caller is cancelled. `value` ignores the
    /// caller's cancellation, so a task that hangs would hold the caller forever.
    public func valueUnlessCancelled() async {
        let (finished, signal) = AsyncStream<Void>.makeStream()
        Task<Void, Never> {
            await value
            signal.finish()
        }
        for await _ in finished {}
    }
}
