import Foundation

// MARK: - Vendor secret rules (GitLab, Hugging Face, Discord webhooks)

extension SensitiveDataDetector {
    // Use `{n}` + `*` rather than `{n,}` to avoid ICU counted-loop stack exhaustion on long values.
    private static let gitlabTokenPattern = compile(
        #"\bgl(?:pat|dt|rt|cbt|ptt|ft|oas|soat|imt|agent)-[A-Za-z0-9_-]{20}[A-Za-z0-9_-]*"#)
    private static let huggingFaceTokenPattern = compile(
        #"\bhf_[A-Za-z0-9]{34}[A-Za-z0-9]*\b"#)
    // Match from the host onward so `matchedFragment` stays scheme-invariant across
    // `https://`, `http://`, and bare webhook forms.
    private static let discordWebhookPattern = compile(
        #"(?i)(?<![A-Za-z0-9+.-])(?:(?:ptb|canary)\.)?discord(?:app)?\.com"#
            + #"/api/(?:v\d{1,2}/)?webhooks/\d{16}\d*/[A-Za-z0-9_-]{32}[A-Za-z0-9_-]*"#
    )

    private static let explicitPlaceholderPrefixes = [
        "yourtoken", "placeholder", "changeme", "redacted", "example"
    ]

    static func gitlabTokenMatches(in text: String) -> [String] {
        allMatches(of: gitlabTokenPattern, in: text).filter { match in
            guard let separator = match.firstIndex(of: "-") else { return true }
            let body = match[match.index(after: separator)...]
            return !isExplicitTokenPlaceholder(body: body, allowSeparatorPrefixes: true)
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

    // Prefix-only check rejects synthetic placeholders (`glpat-your-gitlab-token-here`,
    // `hf_exampleplaceholder...`) without suppressing real tokens ending in `-example`
    // or low-diversity synthetic corpus fixtures.
    private static func isExplicitTokenPlaceholder(
        body: Substring, allowSeparatorPrefixes: Bool
    ) -> Bool {
        let lowered = body.lowercased()
        if explicitPlaceholderPrefixes.contains(where: { lowered.hasPrefix($0) }) {
            return true
        }
        guard allowSeparatorPrefixes else { return false }
        return lowered.hasPrefix("your_") || lowered.hasPrefix("your-")
    }
}
