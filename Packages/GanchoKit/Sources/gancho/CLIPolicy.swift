import ClipboardCore
import Foundation
import GanchoAI
import GanchoKit

/// The CLI's privacy decisions, kept free of I/O so they can be tested.
enum CLIPolicy {
    /// Why `gancho save` refuses `text`, or nil when it may be saved.
    static func saveRefusal(
        for text: String, allowSecret: Bool,
        detector: SensitiveDataDetector = SensitiveDataDetector()
    ) -> String? {
        guard !allowSecret else { return nil }
        let label: String
        if let category = detector.detect(text) {
            label = category.rawValue
        } else {
            let kind = RuleClassifier().classify(text)
            guard kind.prefersMaskedPreview else { return nil }
            label = kind.rawValue
        }
        return "gancho save: the content looks like a secret (\(label)); "
            + "pass --allow-secret to save it anyway."
    }

    /// Builds the CLI search query, excluding sensitive and masked-kind clips
    /// unless the caller explicitly opts in with `--include-sensitive`.
    static func searchQuery(
        text: String, mode: ClipSearchQuery.Mode, includeSensitive: Bool
    ) -> ClipSearchQuery {
        if includeSensitive {
            return ClipSearchQuery(text: text, mode: mode)
        }
        return ClipSearchQuery(
            text: text, mode: mode, kinds: ClipContentKind.unmaskedKinds, excludesSensitive: true)
    }

    /// Why `gancho pin` / `unpin` refuses `item`, or nil when allowed.
    static func pinRefusal(for item: ClipItem, pinned: Bool) -> String? {
        guard ClipSafePresentation.requiresMasking(item) else { return nil }
        let verb = pinned ? "pin" : "unpin"
        return "Clip \(item.id.uuidString) is sensitive; the CLI does not \(verb) sensitive clips."
    }

    /// Why `gancho copy` refuses `item`, or nil when it may be copied. Expiry
    /// is the store's call: `content(for:)` hides exactly the rows retention
    /// will purge, while pinned, board and snippet clips stay copyable.
    static func copyRefusal(for item: ClipItem, reveal: Bool) -> String? {
        if ClipSafePresentation.requiresMasking(item), !reveal {
            return "Clip \(item.id.uuidString) is sensitive; pass --reveal to copy it."
        }
        return nil
    }

    /// Why `gancho copy` refuses its arguments: a misspelled `--local-only`
    /// must stop the copy, not send it to other devices.
    static func copyProblem(in options: CLIOptions) -> String? {
        options.problem(values: [], switches: ["local-only", "reveal"], positionals: 1)
    }

    /// Pasteboard write policy for `gancho copy`: secrets are always concealed,
    /// transient, and local-only; ordinary clips stay Handoff-capable unless
    /// `--local-only` is passed. The text is checked too, because a snippet
    /// saved with `--allow-secret` is not flagged as sensitive.
    static func copyWritePolicy(
        for item: ClipItem, content: ClipContent, localOnly: Bool
    ) -> PasteboardWritePolicy {
        let detector = SensitiveDataDetector()
        let candidates =
            [content.plainText].compactMap(\.self) + (item.parts?.split(content) ?? [])
        let hasSecret = candidates.contains { detector.shouldConceal($0) }
        return .explicitCopy(
            concealed: ClipSafePresentation.requiresMasking(item) || hasSecret,
            localOnly: localOnly)
    }

    /// Says a copy was kept on this Mac. The app's "Not a secret" exceptions are
    /// not on the stored clip, so the check can conceal one the user allowed.
    static func copyNote(for policy: PasteboardWritePolicy) -> String? {
        policy.concealed ? "It reads as a secret, so it stays on this Mac only." : nil
    }

    /// Preserves the CLI's newline-joined text output for `.fileReferences` so
    /// shell pipelines (`pbpaste`, scripts) continue to receive file paths.
    static func copyContent(for content: ClipContent) -> ClipContent {
        switch content {
        case .fileReferences(let paths):
            .text(paths.joined(separator: "\n"))
        case .text, .binary:
            content
        }
    }

    /// Writes `data` readable by the owner only, also when `url` already exists.
    static func writePrivately(_ data: Data, to url: URL) throws {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard fchmod(descriptor, 0o600) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try handle.write(contentsOf: data)
        try handle.close()
    }
}
