import Foundation

/// Platform-neutral view of the OS pasteboard-privacy verdict for this app
/// (macOS "Paste from Other Apps": Ask / Allow / Deny).
public enum PasteboardAccessVerdict: Sendable, Equatable {
    /// Reads succeed immediately (Allow, or pre-27.2 untouched default).
    case allowed
    /// Reads block until the system resolves consent (macOS 27.2+ `.default`
    /// and `.ask` prompt on programmatic access). Capture keeps running —
    /// reads stay off-main and publish `.waitingForSystemConsent` if stalled.
    case ask
    /// Reads silently return nil. Capture must pause and tell the user
    /// instead of burning retries (decision from the privacy spike).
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
    /// On macOS 27.2+, Apple removed the developer preview flag and `.default`
    /// prompts on programmatic access until the user chooses Allow/Deny.
    public struct SystemPasteboardAccessPolicy: PasteboardAccessPolicy {
        public init() {}

        public func currentVerdict() -> PasteboardAccessVerdict {
            let defaultEnforcesAsk: Bool
            if #available(macOS 27.2, *) {
                defaultEnforcesAsk = true
            } else {
                defaultEnforcesAsk = false
            }
            return Self.verdict(
                for: NSPasteboard.general.accessBehavior,
                defaultEnforcesAsk: defaultEnforcesAsk)
        }

        /// Pure mapping isolated for unit testing every `AccessBehavior` value
        /// across both pre-27.2 and 27.2+ enforcement regimes.
        public static func verdict(
            for behavior: NSPasteboard.AccessBehavior,
            defaultEnforcesAsk: Bool
        ) -> PasteboardAccessVerdict {
            switch behavior {
            case .alwaysDeny: .denied
            case .ask: .ask
            case .alwaysAllow: .allowed
            case .default: defaultEnforcesAsk ? .ask : .allowed
            @unknown default: .allowed
            }
        }
    }
#endif
