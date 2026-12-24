#if os(macOS)
    import ClipboardCore
    import Foundation
    import GanchoKit

    /// What one paste into the frontmost app came to.
    public enum PasteBackDelivery: Sendable, Equatable {
        /// There was no content to paste — the clip could not be loaded — so the
        /// panel stayed where it was and no reuse was recorded.
        case unavailable
        /// The content reached the pasteboard. `outcome` says whether ⌘V was
        /// posted as well, or Accessibility limited it to a copy.
        case delivered(PasteBackOutcome)
        /// The user moved to another app before the paste, so nothing was written.
        case switchedApps
        /// The content is a secret and iPhone Mirroring was in front, so nothing
        /// was written.
        case secretNotPasted

        /// Whether this paste action stamps the clip's paste time: also when
        /// Accessibility left it on the pasteboard for the user to paste.
        public var stampsPasteTime: Bool {
            if case .delivered = self { true } else { false }
        }
    }

    /// The one sequence every macOS paste runs — a stored clip, a transformed
    /// one, a filled snippet, or a Smart Paste result — so those entry points
    /// stop drifting apart.
    ///
    /// The order is the contract. The panel hides first and focus gets a beat to
    /// return to the app the user was working in, because ⌘V posted any sooner
    /// lands in whatever still holds focus. Only then is the paste posted and the
    /// timing interval closed. A copy-only outcome is noticed next (a copied
    /// secret already was, by the copier), before any bookkeeping, so the user
    /// learns the paste did not land without waiting on a store write. Last, the reuse ledger credits the intended app only when
    /// the paste really was: a copy-only outcome put nothing into that app, so
    /// crediting it would misreport where the clip was used.
    ///
    /// Presentation stays with the caller: a copy-only outcome is reported through
    /// ``Effects/noticeCopyOnly``, and whatever else an entry point does — a
    /// plain-text confirmation, activation counters, a reuse suggestion, a
    /// snippet's usage count — happens after `deliver` returns.
    @MainActor
    public struct PasteBackWorkflow {
        /// The platform side effects, injected so the sequence is testable without
        /// a panel, a pasteboard, or Accessibility.
        public struct Effects {
            /// Hides the panel so focus can go back to the target app.
            public var hidePanel: @MainActor () -> Void
            /// Waits for that focus hand-back before anything is posted.
            public var waitForFocusToReturn: @MainActor () async -> Void
            /// The app that would receive ⌘V now, nil when unknown.
            public var currentTarget: @MainActor () -> String?
            /// Writes the content and posts ⌘V when Accessibility allows it. Nil
            /// when the app in front changed before it could.
            public var paste:
                @MainActor (ClipContent, _ asPlainText: Bool) async -> PasteBackOutcome?
            /// Tells the user the clip was copied rather than pasted, and why.
            public var noticeCopyOnly: @MainActor () -> Void
            /// Tells the user nothing was pasted because they switched apps.
            public var noticeSwitchedApps: @MainActor () -> Void
            /// Tells the user a secret was not pasted into iPhone Mirroring.
            public var noticeSecretNotPasted: @MainActor () -> Void

            public init(
                hidePanel: @escaping @MainActor () -> Void,
                waitForFocusToReturn: @escaping @MainActor () async -> Void,
                currentTarget: @escaping @MainActor () -> String?,
                paste:
                    @escaping @MainActor (ClipContent, _ asPlainText: Bool) async ->
                    PasteBackOutcome?,
                noticeCopyOnly: @escaping @MainActor () -> Void,
                noticeSwitchedApps: @escaping @MainActor () -> Void,
                noticeSecretNotPasted: @escaping @MainActor () -> Void
            ) {
                self.hidePanel = hidePanel
                self.waitForFocusToReturn = waitForFocusToReturn
                self.currentTarget = currentTarget
                self.paste = paste
                self.noticeCopyOnly = noticeCopyOnly
                self.noticeSwitchedApps = noticeSwitchedApps
                self.noticeSecretNotPasted = noticeSecretNotPasted
            }
        }

        private let effects: Effects

        public init(effects: Effects) {
            self.effects = effects
        }

        /// Pastes `content` into the frontmost app.
        ///
        /// - Parameters:
        ///   - content: What to paste, or nil when the clip could not be loaded —
        ///     in which case nothing else happens.
        ///   - asPlainText: Strips rich representations before writing.
        ///   - intendedTarget: The frontmost app's bundle identifier, which the
        ///     caller reads BEFORE the panel hides.
        ///   - onlyIntoIntended: Pastes nothing if a known `intendedTarget` is no
        ///     longer in front. For content that took a while to prepare.
        ///   - endInterval: Runs exactly once, as soon as the paste is posted or
        ///     abandoned, so a timing interval never includes the bookkeeping.
        ///   - recordReuse: Receives `intendedTarget` when the paste was posted,
        ///     and nil when it was only copied.
        @discardableResult
        public func deliver(
            _ content: ClipContent?,
            asPlainText: Bool,
            intendedTarget: String?,
            onlyIntoIntended: Bool = false,
            endInterval: @MainActor () -> Void = {},
            recordReuse: @MainActor (_ confirmedTarget: String?) async -> Void
        ) async -> PasteBackDelivery {
            guard let content else {
                endInterval()
                return .unavailable
            }
            effects.hidePanel()
            await effects.waitForFocusToReturn()
            let switchedApps =
                onlyIntoIntended && intendedTarget != nil
                && effects.currentTarget() != intendedTarget
            guard !switchedApps, let outcome = await effects.paste(content, asPlainText) else {
                endInterval()
                effects.noticeSwitchedApps()
                return .switchedApps
            }
            endInterval()
            guard outcome != .secretNotPasted else {
                effects.noticeSecretNotPasted()
                return .secretNotPasted
            }
            if outcome == .copiedOnly {
                effects.noticeCopyOnly()
            }
            await recordReuse(outcome == .pasted ? intendedTarget : nil)
            return .delivered(outcome)
        }
    }
#endif
