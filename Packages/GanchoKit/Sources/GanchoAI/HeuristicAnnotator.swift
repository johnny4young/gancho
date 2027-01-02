import Foundation
import GanchoKit

/// Deterministic annotation fallback: runs on EVERY device, zero network,
/// no Apple Intelligence required. This is the `.unavailable` path — when
/// Foundation Models is missing (old hardware, AI disabled in Settings,
/// other platforms), titles degrade gracefully instead of disappearing.
public struct HeuristicAnnotator: ClipAnnotating {
    private let classifier = RuleClassifier()

    public init() {}

    public func annotate(_ text: String) async throws -> ClipAnnotation {
        let kind = classifier.classify(text)
        return ClipAnnotation(title: Self.title(for: text, kind: kind), kind: kind)
    }

    /// Titles are derived per kind so they stay specific without a model:
    /// URLs show their host + leading path, identifiers name their format,
    /// and free text falls back to its first line, clamped.
    /// Secrets go before the clamp, since half of one matches no pattern.
    static func title(for text: String, kind: ClipContentKind) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lead = ModelInputSanitizer.sanitizedPrefix(of: trimmed, length: leadLength)
        // Again at the end: a link's title comes from the link, not from `lead`.
        return ModelInputSanitizer.sanitized(title(for: trimmed, kind: kind, lead: lead))
    }

    /// `title` without secrets. One that was clamped from `text` before titles were
    /// sanitized may hold half a secret, so it is derived again.
    public static func sanitizedTitle(
        _ title: String, of text: String, kind: ClipContentKind
    ) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let unsafe = Self.title(for: trimmed, kind: kind, lead: String(trimmed.prefix(leadLength)))
        return title == unsafe
            ? Self.title(for: trimmed, kind: kind) : ModelInputSanitizer.sanitized(title)
    }

    private static let leadLength = 1_000

    private static func title(
        for trimmed: String, kind: ClipContentKind, lead: String
    ) -> String {
        switch kind {
        case .url:
            if let url = URL(string: trimmed), let host = url.host() {
                let path = url.path()
                let lead = path.split(separator: "/").first.map { "/\($0)" } ?? ""
                return host + lead
            }
            return clampedFirstLine(lead)
        case .email, .phoneNumber, .color, .uuid:
            return clampedFirstLine(lead)
        case .jwt:
            return "JWT token"
        case .json:
            return "JSON · " + clampedFirstLine(lead, limit: 36)
        case .creditCard:
            // Never surface digits in a title.
            return "Card number"
        case .secret:
            // Never surface secret material in a title.
            return "Secret"
        default:
            return clampedFirstLine(lead)
        }
    }

    /// First non-empty line, word-clamped (≤6 words) and length-clamped so
    /// titles match what the model-backed annotator is instructed to emit.
    static func clampedFirstLine(_ text: String, limit: Int = 48) -> String {
        let firstLine =
            text
            .split(separator: "\n", omittingEmptySubsequences: true)
            .first.map(String.init) ?? text
        let words = firstLine.split(separator: " ", omittingEmptySubsequences: true)
        var title = words.prefix(6).joined(separator: " ")
        if title.count > limit {
            title = String(title.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…"
        }
        return title
    }
}
