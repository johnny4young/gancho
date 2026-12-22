import Foundation

/// The one paste that may be waiting to read the clipboard. Checking a long copy
/// takes seconds, and a repeat pressed meanwhile must not paste twice.
@MainActor
public final class ClipboardPasteGate {
    private struct Pending {
        let id: Int
        let endsWithPanel: Bool
        let task: Task<Void, Never>
    }
    private var pending: Pending?
    private var lastID = 0

    public init() {}

    /// Runs `paste`, unless another one is still pending. `paste` stops before
    /// it delivers anything if its task was canceled.
    /// - Parameter endsWithPanel: closing the panel cancels it.
    /// - Returns: the paste's task, nil when it was ignored.
    @discardableResult
    public func run(
        endsWithPanel: Bool, _ paste: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never>? {
        guard pending == nil else { return nil }
        lastID += 1
        let id = lastID
        let task = Task {
            await paste()
            if pending?.id == id { pending = nil }
        }
        pending = Pending(id: id, endsWithPanel: endsWithPanel, task: task)
        return task
    }

    /// Cancels a pending paste that ends with the panel, so another can start.
    public func panelClosed() {
        guard let pending, pending.endsWithPanel else { return }
        pending.task.cancel()
        self.pending = nil
    }
}
