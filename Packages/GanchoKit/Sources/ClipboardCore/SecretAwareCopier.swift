#if os(macOS)
    import Foundation
    import GanchoKit

    /// Every copy the user asks for goes through here. Text that reads as a secret
    /// is concealed, kept on this Mac and cleared after a while.
    ///
    /// Checking a megabyte takes seconds, so long text is written at once,
    /// concealed, and becomes an ordinary copy only when it proves clean and is
    /// still on the pasteboard.
    @MainActor
    public final class SecretAwareCopier {
        public enum Notice: Sendable, Equatable {
            case copied
            /// `onSecret` has already run, so the caller confirms nothing itself.
            case secret
        }

        /// A copy still reading its content, made by `begin()`.
        public struct Ticket: Sendable {
            fileprivate let id: Int
            fileprivate let revision: Int
        }

        /// Up to this many bytes are checked before the write, in under 20 ms.
        nonisolated static let immediateCheckLimit = 4_096

        let writer: any PasteboardWriting
        private let conceals: @MainActor () -> @Sendable (String) -> Bool
        private let onSecret: @MainActor (_ insteadOfPaste: Bool) -> Void
        private let concealedLifetime: Duration
        private let sleep: @MainActor (Duration) async -> Void
        private var latestCopy = 0
        private var publishedChanges = 0
        private var pending: PendingCheck?
        /// The change count of the last secret written by Gancho, until cleared.
        private var secretChange: Int?
        /// Delayed clear for an externally copied secret; kept separate from
        /// `secretChange` so quitting Gancho never wipes another app's copy.
        private var externalSecretClear: (clipID: UUID, task: Task<Void, Never>)?

        /// A copy written concealed whose check has not ended.
        private struct PendingCheck {
            let written: Int
            let bytes: Int
            let task: Task<Void, Never>
        }

        var check: Task<Void, Never>? { pending?.task }
        var externalSecretClearTask: Task<Void, Never>? { externalSecretClear?.task }

        /// The app uses the initializer in GanchoAppCore, which brings the detector.
        /// - Parameters:
        ///   - conceals: the rule for one copy, read when the copy starts.
        ///   - onSecret: tells the user, during `copy` or once a long text is
        ///     checked; true when the copy stands in for a paste.
        package init(
            writer: any PasteboardWriting,
            concealedLifetime: Duration = PasteBackService.defaultConcealedLifetime,
            sleep: @escaping @MainActor (Duration) async -> Void = {
                try? await Task.sleep(for: $0)
            },
            conceals: @escaping @MainActor () -> @Sendable (String) -> Bool,
            onSecret: @escaping @MainActor (_ insteadOfPaste: Bool) -> Void
        ) {
            self.writer = writer
            self.concealedLifetime = concealedLifetime
            self.sleep = sleep
            self.conceals = conceals
            self.onSecret = onSecret
        }

        /// The pasteboard's change count, not counting a checked copy that was
        /// written again: its content stays the same.
        public var revision: Int { writer.changeCount - publishedChanges }

        /// Call before reading what will be copied, then ask `isCurrent` right
        /// before copying it.
        public func begin() -> Ticket {
            latestCopy += 1
            return Ticket(id: latestCopy, revision: revision)
        }

        /// False once a later copy began or something else changed the pasteboard.
        public func isCurrent(_ ticket: Ticket) -> Bool {
            ticket.id == latestCopy && ticket.revision == revision
        }

        /// - Parameters:
        ///   - parts: the texts `content` was joined from. Some secrets are only
        ///     recognized when they are the whole text.
        ///   - concealed: the content is already known to be a secret.
        @discardableResult
        public func copy(
            _ content: ClipContent, parts: [String] = [], asPlainText: Bool,
            concealed: Bool = false, insteadOfPaste: Bool = false
        ) -> Notice {
            latestCopy += 1
            let isSecret = write(
                content, parts: parts, asPlainText: asPlainText, concealed: concealed,
                policy: { .explicitCopy(concealed: $0) },
                onSecret: { [onSecret] in onSecret(insteadOfPaste) }
            ).isSecret
            return isSecret == true ? .secret : .copied
        }

        /// Writes what ⌘V is about to paste, checked the way a copy is. Nobody is
        /// told about a secret: the paste itself is what they asked for.
        func writeForPaste(
            _ content: ClipContent, parts: [String], asPlainText: Bool, into target: String?
        ) -> Int {
            write(
                content, parts: parts, asPlainText: asPlainText, concealed: false,
                policy: { .paste(into: target, concealed: $0) },
                // The target app may still be reading what was just pasted.
                rewriteDelay: PasteBackService.readingTime, onSecret: {}
            ).change
        }

        /// The whole check, for a paste that cannot start out concealed.
        func isSecret(_ content: ClipContent, parts: [String]) async -> Bool {
            await Self.checkInBackground(content, parts, conceals())
        }

        /// - Returns: the write's change count, and whether the content is a
        ///   secret: nil while that is checked.
        private func write(
            _ content: ClipContent, parts: [String], asPlainText: Bool, concealed: Bool,
            policy: @escaping (_ concealed: Bool) -> PasteboardWritePolicy,
            rewriteDelay: Duration = .zero, onSecret: @escaping @MainActor () -> Void
        ) -> (change: Int, isSecret: Bool?) {
            pending?.task.cancel()
            pending = nil
            let conceals = conceals()
            let bytes = Self.textBytes(content)
            let isSecret: Bool? =
                if concealed {
                    true
                } else if parts.reduce(bytes, { $0 + $1.utf8.count }) <= Self.immediateCheckLimit {
                    Self.isSecret(content, parts, conceals)
                } else {
                    nil
                }
            let written = writer.write(
                content, asPlainText: asPlainText, policy: policy(isSecret ?? true))
            if isSecret == true {
                keepSecret(written, onSecret)
            } else if isSecret == nil {
                let task = Task {
                    let isSecret = await Self.checkInBackground(content, parts, conceals)
                    if !isSecret { try? await Task.sleep(for: rewriteDelay) }
                    guard !Task.isCancelled else { return }
                    pending = nil
                    guard writer.changeCount == written else { return }
                    if isSecret {
                        keepSecret(written, onSecret)
                    } else {
                        publish(
                            content, asPlainText: asPlainText, policy: policy(false),
                            replacing: written)
                    }
                }
                pending = PendingCheck(written: written, bytes: bytes, task: task)
            }
            return (written, isSecret)
        }

        /// Waits until a copy of up to `maximumBytes` that is still on the
        /// pasteboard has been checked: until then it reads as a secret.
        /// - Returns: false when that copy is longer, which would take too long.
        package func waitForCheck(maximumBytes: Int) async -> Bool {
            guard let pending, writer.changeCount == pending.written else { return true }
            guard pending.bytes <= maximumBytes else { return false }
            await pending.task.value
            return true
        }

        /// Call when the app quits, since no later clear will run. A copy whose
        /// check has not ended stays concealed and on this Mac: it may be clean,
        /// so it is neither thrown away nor made an ordinary copy.
        public func clearSecretBeforeQuitting() {
            guard let secretChange else { return }
            writer.clear(ifUnchangedSince: secretChange)
        }

        /// Clears a secret after `lifetime`, unless something else was copied.
        /// It runs on the main actor, like every copy, so none can start between
        /// the change-count check and the clear.
        func scheduleClear(ofSecretWrittenAt change: Int, after lifetime: Duration) {
            secretChange = change
            Task {
                await sleep(lifetime)
                writer.clear(ifUnchangedSince: change)
            }
        }

        /// Clears a secret another app copied after `lifetime`, unless something
        /// else was copied. A change that is already stale is ignored, so a slow
        /// save never replaces a newer secret's timer. Quitting never runs it.
        public func scheduleExternalSecretClear(
            of clipID: UUID, at changeCount: Int,
            after lifetime: Duration = PasteBackService.defaultConcealedLifetime,
            onCleared: @escaping @MainActor () -> Void
        ) {
            guard writer.changeCount == changeCount else { return }
            externalSecretClear?.task.cancel()
            let task = Task {
                await sleep(lifetime)
                guard !Task.isCancelled else { return }
                externalSecretClear = nil
                if writer.clear(ifUnchangedSince: changeCount) { onCleared() }
            }
            externalSecretClear = (clipID, task)
        }

        /// Cancels the pending external clear; given a clip, only if it is that clip's.
        public func cancelExternalSecretClear(of clipID: UUID? = nil) {
            guard clipID == nil || clipID == externalSecretClear?.clipID else { return }
            externalSecretClear?.task.cancel()
            externalSecretClear = nil
        }

        private func keepSecret(_ written: Int, _ onSecret: () -> Void) {
            scheduleClear(ofSecretWrittenAt: written, after: concealedLifetime)
            onSecret()
        }

        private func publish(
            _ content: ClipContent, asPlainText: Bool, policy: PasteboardWritePolicy,
            replacing written: Int
        ) {
            guard
                let published = writer.writeIfUnchanged(
                    content, asPlainText: asPlainText, policy: policy, since: written)
            else { return }
            publishedChanges += published - written
        }

        nonisolated private static func textBytes(_ content: ClipContent) -> Int {
            switch content {
            case .text(let text): text.utf8.count
            case .binary(let data, RichText.typeIdentifier): data.count
            case .binary, .fileReferences: 0
            }
        }

        nonisolated private static func isSecret(
            _ content: ClipContent, _ parts: [String], _ conceals: (String) -> Bool
        ) -> Bool {
            (parts + [content.plainText].compactMap(\.self)).contains(where: conceals)
        }

        @concurrent
        nonisolated private static func checkInBackground(
            _ content: ClipContent, _ parts: [String],
            _ conceals: @Sendable (String) -> Bool
        ) async -> Bool {
            // A canceled check never reads as clean.
            isSecret(content, parts) { Task.isCancelled || conceals($0) }
        }
    }
#endif
