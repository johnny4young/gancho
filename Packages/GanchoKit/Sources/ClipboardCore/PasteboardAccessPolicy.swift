import Foundation

/// Platform-neutral view of the OS pasteboard-privacy verdict for this app
/// (macOS "Paste from Other Apps": Ask / Allow / Deny).
public enum PasteboardAccessVerdict: Sendable, Equatable {
    /// Reads succeed immediately (Allow, or enforcement not active).
    case allowed
    /// Reads may block until the user answers the system prompt, so they run
    /// off-main. No prompt could be reproduced on macOS 27.2.1 (26B131).
    case ask
    /// Reads silently return nil, so capture pauses and surfaces guidance
    /// rather than spinning on empty reads.
    case denied
}

/// Injectable so monitor behavior under Deny/Ask is unit-testable without
/// touching System Settings.
public protocol PasteboardAccessPolicy: Sendable {
    func currentVerdict() -> PasteboardAccessVerdict
}

#if os(macOS)
    import AppKit

    /// Real policy over `NSPasteboard.general.accessBehavior` (macOS 15.4+).
    /// `.default` stays `.allowed`: no prompt has been shown yet, and the first
    /// one turns it into `.ask`. On macOS 27.2.1 (26B131) fresh apps reported
    /// `.alwaysAllow` and saw no prompt.
    public struct SystemPasteboardAccessPolicy: PasteboardAccessPolicy {
        public init() {}

        public func currentVerdict() -> PasteboardAccessVerdict {
            guard #available(macOS 15.4, *) else { return .allowed }
            return Self.verdict(for: NSPasteboard.general.accessBehavior)
        }

        @available(macOS 15.4, *)
        static func verdict(for behavior: NSPasteboard.AccessBehavior) -> PasteboardAccessVerdict {
            switch behavior {
            case .alwaysDeny: .denied
            case .ask: .ask
            case .alwaysAllow, .default: .allowed
            @unknown default: .allowed
            }
        }
    }
#endif
