import Foundation

/// The one paste that may be waiting to read the clipboard. Checking a long copy
/// takes seconds, and a repeat pressed meanwhile must not paste twice.
@MainActor
public final class ClipboardPasteGate {
    /// Scopes delivery protection to the exact gated paste that was started.
    public struct Token: Hashable, Sendable {
        fileprivate let id: Int
    }

    private struct Pending {
        let id: Int
        let endsWithPanel: Bool
        var isDelivering = false
        let task: Task<Void, Never>
    }
    private var pending: Pending?
    private var lastID = 0
    private var panelClosings = 0

    public init() {}

    /// Runs `paste`, unless another one is still pending. `paste` stops before
    /// it delivers anything if its task was canceled.
    /// - Parameter endsWithPanel: closing the panel cancels it until
    ///   `beginDelivery(_:)` is called with its token.
    /// - Returns: the paste's task, nil when it was ignored.
    @discardableResult
    public func run(
        endsWithPanel: Bool, _ paste: @escaping @MainActor (Token) async -> Void
    ) -> Task<Void, Never>? {
        guard pending == nil else { return nil }
        lastID += 1
        let id = lastID
        let token = Token(id: id)
        let task = Task {
            await paste(token)
            if pending?.id == id { pending = nil }
        }
        pending = Pending(id: id, endsWithPanel: endsWithPanel, task: task)
        return task
    }

    @discardableResult
    public func run(
        endsWithPanel: Bool, _ paste: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never>? {
        run(endsWithPanel: endsWithPanel) { _ in await paste() }
    }

    /// Marks the paste for `token` as delivering so hiding the panel for paste
    /// hand-back does not cancel it or its caret move.
    public func beginDelivery(_ token: Token) {
        guard pending?.id == token.id else { return }
        pending?.isDelivering = true
    }

    /// What a paste reads before it can `run`, nil if the panel closed meanwhile.
    public func whilePanelOpen<Value>(_ read: @MainActor () async -> Value?) async -> Value? {
        let before = panelClosings
        let value = await read()
        return panelClosings == before ? value : nil
    }

    /// Cancels a pending paste that ends with the panel, so another can start.
    public func panelClosed() {
        panelClosings += 1
        guard let pending, pending.endsWithPanel, !pending.isDelivering else { return }
        pending.task.cancel()
        self.pending = nil
    }
}
