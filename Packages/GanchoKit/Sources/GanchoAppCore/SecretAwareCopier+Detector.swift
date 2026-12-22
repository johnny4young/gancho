#if os(macOS)
    import ClipboardCore
    import Foundation
    import GanchoAI
    import GanchoKit

    extension SecretAwareCopier {
        /// Conceals what the app's detector flags, honoring "Not a secret".
        public convenience init(
            writer: any PasteboardWriting = SystemPasteboardWriter(),
            policy: @escaping @MainActor () -> SecretDetectionPolicy,
            onSecret: @escaping @MainActor (_ insteadOfPaste: Bool) -> Void
        ) {
            self.init(
                writer: writer,
                conceals: {
                    let policy = policy()
                    return { SensitiveDataDetector().shouldConceal($0, policy: policy) }
                },
                onSecret: onSecret)
        }

        /// Copies a stored clip, unless it became protected, expired, edited or
        /// disallowed, or the clipboard changed, while it was read. Nil when it
        /// was not copied.
        public func copyClip(
            id: UUID,
            metadata: @Sendable (UUID) async throws -> ClipItem?,
            content: @Sendable (UUID) async throws -> ClipContent?,
            isAllowed: () -> Bool
        ) async -> Notice? {
            guard isAllowed() else { return nil }
            let ticket = begin()
            guard
                let payload = await ClipSafeDelivery.load(
                    id: id, metadata: metadata, content: content),
                isAllowed(), isCurrent(ticket)
            else { return nil }
            return copy(
                payload.content, parts: payload.item.parts?.split(payload.content) ?? [],
                asPlainText: false)
        }
    }
#endif
