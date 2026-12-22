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
        private var latestCopy = 0
        private var publishedChanges = 0
        private(set) var check: Task<Void, Never>?

        /// The app uses the initializer in GanchoAppCore, which brings the detector.
        /// - Parameters:
        ///   - conceals: the rule for one copy, read when the copy starts.
        ///   - onSecret: tells the user, during `copy` or once a long text is
        ///     checked; true when the copy stands in for a paste.
        package init(
            writer: any PasteboardWriting,
            concealedLifetime: Duration = PasteBackService.defaultConcealedLifetime,
            conceals: @escaping @MainActor () -> @Sendable (String) -> Bool,
            onSecret: @escaping @MainActor (_ insteadOfPaste: Bool) -> Void
        ) {
            self.writer = writer
            self.concealedLifetime = concealedLifetime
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
            check?.cancel()
            check = nil
            let conceals = conceals()
            let isSecret: Bool? =
                if concealed {
                    true
                } else if Self.checkedBytes(content, parts) <= Self.immediateCheckLimit {
                    Self.isSecret(content, parts, conceals)
                } else {
                    nil
                }
            let written = writer.write(
                content, asPlainText: asPlainText,
                policy: .explicitCopy(concealed: isSecret ?? true))
            switch isSecret {
            case true?:
                keepSecret(written, insteadOfPaste)
                return .secret
            case false?: break
            case nil:
                check = Task {
                    let isSecret = await Self.checkInBackground(content, parts, conceals)
                    guard !Task.isCancelled, writer.changeCount == written else { return }
                    if isSecret {
                        keepSecret(written, insteadOfPaste)
                    } else {
                        publish(content, asPlainText: asPlainText, replacing: written)
                    }
                }
            }
            return .copied
        }

        private func keepSecret(_ written: Int, _ insteadOfPaste: Bool) {
            writer.scheduleClear(ifUnchangedSince: written, after: concealedLifetime)
            onSecret(insteadOfPaste)
        }

        private func publish(_ content: ClipContent, asPlainText: Bool, replacing written: Int) {
            guard
                let published = writer.writeIfUnchanged(
                    content, asPlainText: asPlainText, policy: .explicitCopy(), since: written)
            else { return }
            publishedChanges += published - written
        }

        nonisolated private static func checkedBytes(
            _ content: ClipContent, _ parts: [String]
        ) -> Int {
            let size =
                switch content {
                case .text(let text): text.utf8.count
                case .binary(let data, RichText.typeIdentifier): data.count
                case .binary, .fileReferences: 0
                }
            return parts.reduce(size) { $0 + $1.utf8.count }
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

    extension PasteboardWriting {
        func scheduleClear(ifUnchangedSince changeCount: Int, after lifetime: Duration) {
            Task {
                try? await Task.sleep(for: lifetime)
                clear(ifUnchangedSince: changeCount)
            }
        }
    }
#endif
