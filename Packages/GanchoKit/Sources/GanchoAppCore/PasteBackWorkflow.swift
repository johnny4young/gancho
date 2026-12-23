#if os(macOS)
    import ClipboardCore
    import Foundation
    import GanchoAI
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
        /// A pending scan was cancelled (surface closed) or deduplicated.
        case cancelled

        /// Whether this paste action stamps the clip's paste time: also when
        /// Accessibility left it on the pasteboard for the user to paste.
        public var stampsPasteTime: Bool {
            if case .delivered = self { true } else { false }
        }
    }

    /// Surface that initiated a paste, so hiding one surface cancels only its
    /// own in-flight >4 KiB secret scan.
    public enum PasteOrigin: Sendable, Equatable {
        case panel
        case quickPaste
        case other
    }

    /// Result of evaluating whether an Accessibility paste-back must conceal
    /// the clip's content.
    public struct PasteConcealmentDecision: Sendable, Equatable {
        public let concealed: Bool
        public let waitedForScan: Bool

        public init(concealed: Bool, waitedForScan: Bool) {
            self.concealed = concealed
            self.waitedForScan = waitedForScan
        }
    }

    /// Evaluates unflagged-secret concealment for Accessibility paste-back so
    /// the decision stays in `GanchoAppCore` and runs off `@MainActor` above
    /// `SecretAwareCopier.immediateCheckLimit`.
    public enum PasteConcealment {
        /// Resolves concealment for `item` and `content`. Returns `nil` only
        /// when a background scan is cancelled before completing.
        public static func resolve(
            item: ClipItem,
            content: ClipContent,
            canPostPaste: Bool,
            policy: SecretDetectionPolicy,
            detector: SensitiveDataDetector = SensitiveDataDetector()
        ) async -> PasteConcealmentDecision? {
            let flagged = ClipSafePresentation.requiresMasking(item)
            // Copy-only mode hands off to `SecretAwareCopier.copy(...)`, which
            // writes immediately as concealed and scans in the background.
            guard canPostPaste else {
                return PasteConcealmentDecision(concealed: flagged, waitedForScan: false)
            }
            if flagged {
                return PasteConcealmentDecision(concealed: true, waitedForScan: false)
            }
            let rawBytes = SecretAwareCopier.textBytes(content)
            let estimatedBytes = item.parts == nil ? rawBytes : rawBytes * 2
            if estimatedBytes <= SecretAwareCopier.immediateCheckLimit {
                let candidates =
                    [content.plainText].compactMap(\.self) + (item.parts?.split(content) ?? [])
                let concealed = candidates.contains {
                    detector.shouldConceal($0, policy: policy)
                }
                return PasteConcealmentDecision(concealed: concealed, waitedForScan: false)
            }
            guard
                let concealed = await scanInBackground(
                    content: content, parts: item.parts, policy: policy, detector: detector)
            else {
                return nil
            }
            return PasteConcealmentDecision(concealed: concealed, waitedForScan: true)
        }

        @concurrent
        nonisolated private static func scanInBackground(
            content: ClipContent,
            parts: ClipParts?,
            policy: SecretDetectionPolicy,
            detector: SensitiveDataDetector
        ) async -> Bool? {
            guard !Task.isCancelled else { return nil }
            let candidates =
                [content.plainText].compactMap(\.self) + (parts?.split(content) ?? [])
            for candidate in candidates {
                if Task.isCancelled { return nil }
                if detector.shouldConceal(candidate, policy: policy) { return true }
            }
            return Task.isCancelled ? nil : false
        }
    }

    /// Serializes slow (>4 KiB) paste-back secret scans without dropping
    /// distinct queued pastes (paste stack, cyclic paste) or cancelling
    /// unrelated surfaces when a panel hides.
    @MainActor
    public final class PasteScanGate {
        public struct Key: Hashable, Sendable {
            public let itemID: UUID
            public let asPlainText: Bool

            public init(itemID: UUID, asPlainText: Bool) {
                self.itemID = itemID
                self.asPlainText = asPlainText
            }
        }

        private final class Entry {
            let id: Int
            let key: Key
            let origin: PasteOrigin
            var isCancelled = false
            var isDelivering = false
            var cancelScan: (() -> Void)?
            var waiter: CheckedContinuation<Void, Never>?

            init(id: Int, key: Key, origin: PasteOrigin) {
                self.id = id
                self.key = key
                self.origin = origin
            }
        }

        private var queue: [Entry] = []
        private var nextID = 0

        public init() {}

        /// Runs `scan` and then `deliver` in FIFO order for distinct keys,
        /// ignoring duplicate requests for a key whose scan is still in flight.
        public func run(
            key: Key,
            origin: PasteOrigin,
            scan: @escaping @MainActor () async -> PasteConcealmentDecision?,
            deliver: @escaping @MainActor (PasteConcealmentDecision) async -> PasteBackDelivery
        ) async -> PasteBackDelivery {
            if queue.contains(where: { $0.key == key && !$0.isCancelled && !$0.isDelivering }) {
                return .cancelled
            }
            nextID += 1
            let entry = Entry(id: nextID, key: key, origin: origin)
            let mustWait = !queue.isEmpty
            queue.append(entry)
            if mustWait {
                await withCheckedContinuation { continuation in
                    entry.waiter = continuation
                }
            }
            guard !entry.isCancelled else {
                removeAndWakeNext(entry)
                return .cancelled
            }
            let scanTask = Task<PasteConcealmentDecision?, Never> { await scan() }
            entry.cancelScan = { scanTask.cancel() }
            let decision = await scanTask.value
            entry.cancelScan = nil
            guard !entry.isCancelled, let decision else {
                removeAndWakeNext(entry)
                return .cancelled
            }
            // Entering delivery: hiding the initiating surface must not cancel it.
            entry.isDelivering = true
            let delivery = await deliver(decision)
            removeAndWakeNext(entry)
            return delivery
        }

        /// Cancels every queued or scanning paste belonging to `origin` that
        /// has not yet entered delivery.
        public func cancel(origin: PasteOrigin) {
            var removedQueued: [Entry] = []
            for entry in queue where entry.origin == origin && !entry.isDelivering {
                entry.isCancelled = true
                if let cancelScan = entry.cancelScan {
                    cancelScan()
                } else if let waiter = entry.waiter {
                    entry.waiter = nil
                    removedQueued.append(entry)
                    waiter.resume()
                }
            }
            if !removedQueued.isEmpty {
                let ids = Set(removedQueued.map(\.id))
                queue.removeAll { ids.contains($0.id) }
            }
        }

        private func removeAndWakeNext(_ entry: Entry) {
            let wasFront = queue.first?.id == entry.id
            queue.removeAll { $0.id == entry.id }
            if wasFront, let next = queue.first, let waiter = next.waiter {
                next.waiter = nil
                waiter.resume()
            }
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
            /// Writes the content and posts ⌘V when Accessibility allows it.
            public var paste: @MainActor (ClipContent, _ asPlainText: Bool) -> PasteBackOutcome
            /// Tells the user the clip was copied rather than pasted, and why.
            public var noticeCopyOnly: @MainActor () -> Void
            /// Tells the user nothing was pasted because they switched apps.
            public var noticeSwitchedApps: @MainActor () -> Void

            public init(
                hidePanel: @escaping @MainActor () -> Void,
                waitForFocusToReturn: @escaping @MainActor () async -> Void,
                currentTarget: @escaping @MainActor () -> String?,
                paste: @escaping @MainActor (ClipContent, _ asPlainText: Bool) -> PasteBackOutcome,
                noticeCopyOnly: @escaping @MainActor () -> Void,
                noticeSwitchedApps: @escaping @MainActor () -> Void
            ) {
                self.hidePanel = hidePanel
                self.waitForFocusToReturn = waitForFocusToReturn
                self.currentTarget = currentTarget
                self.paste = paste
                self.noticeCopyOnly = noticeCopyOnly
                self.noticeSwitchedApps = noticeSwitchedApps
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
            if onlyIntoIntended, let intendedTarget, effects.currentTarget() != intendedTarget {
                endInterval()
                effects.noticeSwitchedApps()
                return .switchedApps
            }
            let outcome = effects.paste(content, asPlainText)
            endInterval()
            if outcome == .copiedOnly {
                effects.noticeCopyOnly()
            }
            await recordReuse(outcome == .pasted ? intendedTarget : nil)
            return .delivered(outcome)
        }
    }
#endif
