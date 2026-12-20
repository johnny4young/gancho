import Foundation

/// Decides whether reopening the panel starts fresh on All clips: after it sat
/// hidden for `resetInterval`, or after an action that dismissed the open panel.
public struct PanelFreshOpen: Sendable {
    public static let resetInterval: Duration = .seconds(30)

    private var hiddenAt: ContinuousClock.Instant?
    private var completedAction = false

    public init() {}

    public mutating func noteHidden(at now: ContinuousClock.Instant = .now) {
        hiddenAt = now
    }

    /// Only an action that dismisses the open panel counts; a copy that leaves
    /// it open keeps the session.
    public mutating func noteCompletedAction(panelVisible: Bool, dismissesPanel: Bool) {
        if panelVisible, dismissesPanel { completedAction = true }
    }

    /// Read on every show and cleared either way, so a reset skipped to keep an
    /// inline edit never fires on a later reopen.
    public mutating func consumeReset(
        at now: ContinuousClock.Instant = .now, preservingEdit: Bool = false
    ) -> Bool {
        defer {
            hiddenAt = nil
            completedAction = false
        }
        guard !preservingEdit else { return false }
        if completedAction { return true }
        guard let hiddenAt else { return false }
        return hiddenAt.duration(to: now) >= Self.resetInterval
    }
}
