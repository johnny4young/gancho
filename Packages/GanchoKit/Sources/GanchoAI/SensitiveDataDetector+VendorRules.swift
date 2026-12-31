import Foundation

// MARK: - Vendor secret rules (GitLab, Hugging Face, Discord webhooks)

extension SensitiveDataDetector {
    // Use `{n}` + `*` rather than `{n,}` to avoid ICU counted-loop stack exhaustion on long values.
    // ASCII non-alnum lookarounds avoid `\b` treating `_` and combining marks as word characters.
    private static let gitlabTokenPattern = compile(
        #"(?<![A-Za-z0-9])gl(?:pat|dt|rt|cbt|ptt|ft|oas|soat|imt|agent)-"#
            + #"[A-Za-z0-9_-]{20}[A-Za-z0-9_-]*(?:\.[0-9A-Za-z_-]+)*"#
    )
    private static let huggingFaceTokenPattern = compile(
        #"(?<![A-Za-z0-9])hf_[A-Za-z0-9]{34}[A-Za-z0-9]*"#)
    // Match from the host onward so `matchedFragment` stays scheme-invariant across
    // `https://`, `http://`, and bare webhook forms.
    private static let discordWebhookPattern = compile(
        #"(?i)(?<![A-Za-z0-9+.-])(?:(?:ptb|canary)\.)?discord(?:app)?\.com(?::[0-9]{1,5})?"#
            + #"/api/(?:v[0-9]{1,2}/)?webhooks/[0-9]{16}[0-9]*/[A-Za-z0-9_-]{32}[A-Za-z0-9_-]*"#
    )

    private static let explicitPlaceholderPrefixes = [
        "yourtoken", "placeholder", "changeme", "redacted", "example"
    ]

    private static let placeholderWords = [
        "placeholder", "changeme", "redacted", "example", "replace",
        "insert", "gitlab", "token", "secret", "access", "sample",
        "dummy", "value", "goes", "here", "your", "fake", "mock",
        "test", "demo", "api", "key", "pat", "hf", "me"
    ]

    static func gitlabTokenMatches(in text: String) -> [String] {
        allMatches(of: gitlabTokenPattern, in: text).filter { match in
            guard let separator = match.firstIndex(of: "-") else { return true }
            let body = match[match.index(after: separator)...]
            // Inspect only the pre-dot base so suffixes (`.txt`, `.01`) cannot hide a placeholder.
            let base = body.prefix { $0 != "." }
            return !isExplicitTokenPlaceholder(body: base, allowSeparatorPrefixes: true)
        }
    }

    static func huggingFaceTokenMatches(in text: String) -> [String] {
        allMatches(of: huggingFaceTokenPattern, in: text).filter { match in
            guard let separator = match.firstIndex(of: "_") else { return true }
            let body = match[match.index(after: separator)...]
            return !isExplicitTokenPlaceholder(body: body, allowSeparatorPrefixes: false)
        }
    }

    static func discordWebhookMatches(in text: String) -> [String] {
        allMatches(of: discordWebhookPattern, in: text)
    }

    // Reject only bodies that start with a placeholder marker and have nothing
    // credential-like left after stripping placeholder words and separators.
    // Random tokens starting with words like `Example` or `your_` stay detected,
    // as do low-diversity synthetic corpus fixtures without a placeholder prefix.
    private static func isExplicitTokenPlaceholder(
        body: Substring, allowSeparatorPrefixes: Bool
    ) -> Bool {
        let lowered = body.lowercased()
        guard
            let prefix = matchedPlaceholderPrefix(
                in: lowered, allowSeparatorPrefixes: allowSeparatorPrefixes
            )
        else {
            return false
        }
        let remainder = stripPlaceholderPrefixRuns(from: lowered.dropFirst(prefix.count))
        return remainder.isEmpty || Set(remainder).count <= 2
    }

    private static func matchedPlaceholderPrefix(
        in lowered: String, allowSeparatorPrefixes: Bool
    ) -> String? {
        if let match = explicitPlaceholderPrefixes.first(where: { lowered.hasPrefix($0) }) {
            return match
        }
        guard allowSeparatorPrefixes else { return nil }
        if lowered.hasPrefix("your_") { return "your_" }
        if lowered.hasPrefix("your-") { return "your-" }
        return nil
    }

    private static func stripPlaceholderPrefixRuns(from value: Substring) -> Substring {
        var rest = value
        while !rest.isEmpty {
            if rest.first == "-" || rest.first == "_" {
                rest.removeFirst()
            } else if let word = placeholderWords.first(where: { rest.hasPrefix($0) }) {
                rest = rest.dropFirst(word.count)
            } else {
                break
            }
        }
        return rest
    }
}
