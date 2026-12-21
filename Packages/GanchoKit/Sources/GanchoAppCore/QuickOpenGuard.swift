import Foundation

/// Keeps one quick-open per action in flight and ties the panel dismissal to the
/// presentation that started it, so a repeated shortcut opens one tab and a
/// slow open never hides a panel the user has since reopened.
public struct QuickOpenGuard: Sendable {
    public enum Action: Hashable, Sendable {
        case openURL
        case revealInFinder
    }

    public struct Ticket: Sendable {
        let action: Action
        let presentation: Int
    }

    private var running: Set<Action> = []

    public init() {}

    /// Nil while the same action is already running.
    public mutating func begin(_ action: Action, presentation: Int) -> Ticket? {
        guard running.insert(action).inserted else { return nil }
        return Ticket(action: action, presentation: presentation)
    }

    public mutating func finish(_ ticket: Ticket) {
        running.remove(ticket.action)
    }

    public func mayDismissPanel(_ ticket: Ticket, presentation: Int) -> Bool {
        ticket.presentation == presentation
    }
}
