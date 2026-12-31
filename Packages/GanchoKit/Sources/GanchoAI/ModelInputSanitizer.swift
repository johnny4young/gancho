import Foundation

/// Deterministic, span-level redaction of secret-SHAPED tokens from text that
/// is about to be sent to the on-device model. The live prompt evaluation
/// proved that instructions alone cannot stop the system model from echoing a
/// key that appears in its input ("faithful" summaries reproduce it), so the
/// only reliable guarantee is structural: the model never sees the secret in
/// the first place — what it never saw, it cannot echo.
///
/// Scope is deliberately narrow: structured secrets (PEM blocks, known token
/// prefixes, JWTs, bearer headers, KEY=value assignments, Luhn-valid card
/// runs). General PII stays with `PIIRedactor` — that is a USER action with
/// its own semantics, while this is an internal boundary applied to every
/// model call. Callers still gate whole sensitive clips off before this runs;
/// this catches the mixed-content case (one key line inside an ordinary memo).
public enum ModelInputSanitizer {
    public static let placeholder = "[redacted]"

    /// Replaces every secret-shaped span with `[redacted]` (assignments keep
    /// their variable name so the surrounding text still reads). Idempotent.
    /// Runs stripped-before-raw per pattern so partial raw prefixes never
    /// strand a secret tail.
    public static func sanitized(_ text: String) -> String {
        var output = text
        var stripped = JoiningScalars.strip(from: output)

        func refreshIfChanged(_ next: String) {
            guard next != output else { return }
            output = next
            if stripped != nil { stripped = JoiningScalars.strip(from: output) }
        }

        for pattern in Self.spanPatterns {
            if let current = stripped,
                let next = replaceWholeSpans(pattern, in: output, using: current)
            {
                refreshIfChanged(next)
            }
            let afterRaw = pattern.stringByReplacingMatches(
                in: output, range: NSRange(output.startIndex..., in: output),
                withTemplate: placeholder)
            refreshIfChanged(afterRaw)
        }

        if let current = stripped, let next = replaceAssignments(in: output, using: current) {
            refreshIfChanged(next)
        }
        let afterAssignment = Self.assignmentPattern.stringByReplacingMatches(
            in: output, range: NSRange(output.startIndex..., in: output),
            withTemplate: "$1 \(placeholder)")
        refreshIfChanged(afterAssignment)

        if let current = stripped, let next = redactingLuhnRuns(in: output, using: current) {
            output = next
        }
        return redactingLuhnRuns(in: output)
    }

    // MARK: - Patterns

    /// Whole-span secrets: PEM blocks, vendor token prefixes, JWTs, bearer
    /// credentials. Compiled once; a pattern that fails to compile is a
    /// programmer error caught by the unit tests.
    private static let spanPatterns: [NSRegularExpression] = [
        // PEM private key blocks (multi-line).
        "-----BEGIN [A-Z ]*PRIVATE KEY-----[\\s\\S]*?-----END [A-Z ]*PRIVATE KEY-----",
        // Vendor-prefixed API tokens (OpenAI/Stripe-style sk-/pk-/rk-, GitHub,
        // Slack, AWS access key ids).
        "\\b(?:sk|pk|rk)-[A-Za-z0-9_-]{8,}\\b",
        "\\bghp_[A-Za-z0-9]{20,}\\b",
        "\\bgithub_pat_[A-Za-z0-9_]{20,}\\b",
        "\\bxox[a-z]-[A-Za-z0-9-]{10,}\\b",
        "\\bAKIA[0-9A-Z]{16}\\b",
        // JWTs (three base64url segments, the first decoding to a JSON header).
        "\\beyJ[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{5,}\\.[A-Za-z0-9_-]{5,}\\b",
        // Bearer / Authorization credentials.
        "(?i)\\bbearer\\s+[A-Za-z0-9._~+/=-]{16,}"
    ].map {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: $0)
    }

    /// `API_KEY=…` / `password: …` assignments — the VALUE is redacted, the
    /// name survives so the sentence still reads. Compound names follow
    /// `SecretNamePattern`, so `keyword:`, `monkey:`, and `NOPASSWD:` never match.
    private static let assignmentPattern: NSRegularExpression = {
        let name =
            SecretNamePattern.compoundPrefix + "(?:api[_-]?key|secret|token|password|passwd)"
            + "|[A-Za-z0-9_-]+[_-]key|key"
        // swiftlint:disable:next force_try
        return try! NSRegularExpression(
            pattern: "(?i)\\b((?:\(name))s?\\b\\s*[=:])\\s*[^\\s\"']{8,}")
    }()

    /// Card-shaped digit runs (13–19 digits with optional spaces/dashes) are
    /// redacted only when they Luhn-validate — order numbers and phone-like
    /// runs fail the checksum and survive.
    private static let digitRunPattern: NSRegularExpression = {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: "\\b\\d(?:[ -]?\\d){12,18}\\b")
    }()

    private static func redactingLuhnRuns(in text: String) -> String {
        let matches = digitRunPattern.matches(
            in: text, range: NSRange(text.startIndex..., in: text))
        var output = text
        // Replace back-to-front so earlier ranges stay valid.
        for match in matches.reversed() {
            guard let range = Range(match.range, in: output) else { continue }
            let digits = output[range].filter(\.isNumber)
            guard CardNumberValidator.isValid(String(digits)) else { continue }
            output.replaceSubrange(range, with: placeholder)
        }
        return output
    }

    private static func replaceWholeSpans(
        _ pattern: NSRegularExpression,
        in raw: String,
        using stripped: JoiningScalars.StrippedText
    ) -> String? {
        let full = NSRange(stripped.text.startIndex..., in: stripped.text)
        let replacements = pattern.matches(in: stripped.text, range: full).compactMap {
            match -> (Range<String.Index>, String)? in
            stripped.rawRange(for: match.range).map { ($0, placeholder) }
        }
        return applyReplacements(replacements, to: raw)
    }

    private static func replaceAssignments(
        in raw: String,
        using stripped: JoiningScalars.StrippedText
    ) -> String? {
        let full = NSRange(stripped.text.startIndex..., in: stripped.text)
        let replacements = Self.assignmentPattern.matches(in: stripped.text, range: full)
            .compactMap { match -> (Range<String.Index>, String)? in
                guard let rawGroup1 = stripped.rawRange(for: match.range(at: 1)),
                    let rawWhole = stripped.rawRange(for: match.range),
                    rawGroup1.upperBound <= rawWhole.upperBound
                else { return nil }
                return (rawGroup1.upperBound..<rawWhole.upperBound, " \(placeholder)")
            }
        return applyReplacements(replacements, to: raw)
    }

    private static func redactingLuhnRuns(
        in raw: String,
        using stripped: JoiningScalars.StrippedText
    ) -> String? {
        let full = NSRange(stripped.text.startIndex..., in: stripped.text)
        let replacements = digitRunPattern.matches(in: stripped.text, range: full).compactMap {
            match -> (Range<String.Index>, String)? in
            guard let strippedRange = Range(match.range, in: stripped.text),
                let rawRange = stripped.rawRange(for: match.range)
            else { return nil }
            let digits = stripped.text[strippedRange].filter(\.isNumber)
            guard CardNumberValidator.isValid(String(digits)) else { return nil }
            return (rawRange, placeholder)
        }
        return applyReplacements(replacements, to: raw)
    }

    private static func applyReplacements(
        _ replacements: [(range: Range<String.Index>, replacement: String)],
        to raw: String
    ) -> String? {
        guard !replacements.isEmpty else { return nil }
        var result = ""
        var cursor = raw.startIndex
        for item in replacements {
            let lower = max(item.range.lowerBound, cursor)
            guard item.range.upperBound > lower else { continue }
            if lower > cursor {
                result += JoiningScalars.slice(raw, range: cursor..<lower)
            }
            result += item.replacement
            cursor = item.range.upperBound
        }
        if cursor < raw.endIndex {
            result += JoiningScalars.slice(raw, range: cursor..<raw.endIndex)
        }
        return result == raw ? nil : result
    }
}
