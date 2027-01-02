import Foundation

// MARK: - Vendor secret rules (GitLab, Hugging Face, Discord webhooks)

extension SensitiveDataDetector {
    /// A literal `\n` or `%3A` ends in a letter or digit but still starts a new token.
    private static let afterEscape = #"(?<=\\[nrt]|%[0-9A-Fa-f]{2})"#
    /// ASCII lookaround: `\b` treats `_` and combining marks as word characters.
    private static let tokenStart = "(?:(?<![A-Za-z0-9])|\(afterEscape))"
    /// Keeps `evil-hooks.slack.com` and `sub.discord.com` out.
    static let webhookHostStart = "(?:(?<![A-Za-z0-9+.-])|\(afterEscape))"
    /// JSON may escape `/` as `\/`.
    static let webhookSlash = #"\\?/"#

    // `{n}` + `*` rather than `{n,}`, and a capped dotted suffix (routable tokens use two
    // parts): ICU exhausts its stack on a long run of either and reports no match.
    private static let gitlabTokenPattern = TokenPattern(
        "gl(?:pat|dt|rtr?|cbt|jsrt|ptt|ft|oas|soat|imt|agent|wt|ffct|hcat)-"
            + #"[A-Za-z0-9_-]{20}[A-Za-z0-9_-]*(?:\.[0-9A-Za-z_-]+){0,4}"#,
        start: tokenStart)
    private static let huggingFaceTokenPattern = TokenPattern(
        "hf_[A-Za-z0-9]{34}[A-Za-z0-9]*", start: tokenStart)
    // Match from the host onward so `matchedFragment` stays scheme-invariant across
    // `https://`, `http://`, and bare webhook forms.
    private static let discordWebhookPattern = TokenPattern(
        #"(?:(?:ptb|canary)\.)?discord(?:app)?\.com(?::[0-9]{1,5})?"#
            + webhookSlash + "api" + webhookSlash + "(?:v[0-9]{1,2}" + webhookSlash + ")?"
            + "webhooks" + webhookSlash + "[0-9]{16}[0-9]*" + webhookSlash
            + "[A-Za-z0-9_-]{32}[A-Za-z0-9_-]*",
        start: webhookHostStart, options: .caseInsensitive)

    static func gitlabTokenMatches(in reading: JoiningScalars.Reading) -> [MatchedSpan] {
        // Judge only the pre-dot base so a suffix (`.txt`, `.01`) cannot hide a placeholder.
        allMatches(of: gitlabTokenPattern, in: reading) { match in
            !isNameLike(match.drop { $0 != "-" }.prefix { $0 != "." })
        }
    }

    static func huggingFaceTokenMatches(in reading: JoiningScalars.Reading) -> [MatchedSpan] {
        allMatches(of: huggingFaceTokenPattern, in: reading) { match in
            !isNameLike(match.drop { $0 != "_" })
        }
    }

    static func discordWebhookMatches(in reading: JoiningScalars.Reading) -> [MatchedSpan] {
        allMatches(of: discordWebhookPattern, in: reading)
    }

    /// Placeholders and resource names (`-your-token-here`, `-k8s-prod-7d9f8b6c5d`) are
    /// plain words, or short single-case segments. A random body is almost never either.
    /// One unpadded run stays a token, so an all-lowercase secret is never dropped.
    private static func isNameLike(_ body: Substring) -> Bool {
        let segments = body.split { $0 == "-" || $0 == "_" }
        guard segments.count > 1 || body.hasSuffix("0000") else { return false }
        if segments.allSatisfy(isPlainWord) { return true }
        let isMixedCase =
            body.contains(where: \.isUppercase) && body.contains(where: \.isLowercase)
        return segments.count > 1 && !isMixedCase && segments.allSatisfy { $0.count < 16 }
    }

    /// Letters in one case (or capitalized), then optional digits: `prod`, `v2`, `here0000`.
    private static func isPlainWord(_ word: Substring) -> Bool {
        let letters = word.prefix(while: \.isLetter)
        return word.dropFirst(letters.count).allSatisfy(\.isNumber)
            && (letters.dropFirst().allSatisfy(\.isLowercase)
                || letters.allSatisfy(\.isUppercase))
    }
}
