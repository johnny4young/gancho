import Foundation

// MARK: - Vendor secret rules (GitLab, Hugging Face, Discord webhooks)

extension SensitiveDataDetector {
    // `{n}` + `*` rather than `{n,}`: ICU exhausts its stack on a long `{n,}` run and reports no match.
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

    static func gitlabTokenMatches(in text: String) -> [String] {
        // Judge only the pre-dot base so a suffix (`.txt`, `.01`) cannot hide a placeholder.
        allMatches(of: gitlabTokenPattern, in: text).filter { match in
            !isPlainWords(match.drop { $0 != "-" }.prefix { $0 != "." })
        }
    }

    static func huggingFaceTokenMatches(in text: String) -> [String] {
        allMatches(of: huggingFaceTokenPattern, in: text).filter { match in
            !isPlainWords(match.drop { $0 != "_" })
        }
    }

    static func discordWebhookMatches(in text: String) -> [String] {
        allMatches(of: discordWebhookPattern, in: text)
    }

    /// Placeholders and resource names (`-your-token-here`, `-prod-cluster-v2`,
    /// `_placeholder0000`) are words with optional trailing digits; a random body almost never is.
    /// One unpadded run stays a token, so an all-lowercase secret is never dropped.
    private static func isPlainWords(_ body: Substring) -> Bool {
        let words = body.split { $0 == "-" || $0 == "_" }
        guard words.count > 1 || body.hasSuffix("0000") else { return false }
        return words.allSatisfy { word in
            let letters = word.prefix(while: \.isLetter)
            return word.dropFirst(letters.count).allSatisfy(\.isNumber)
                && (letters.dropFirst().allSatisfy(\.isLowercase)
                    || letters.allSatisfy(\.isUppercase))
        }
    }
}
