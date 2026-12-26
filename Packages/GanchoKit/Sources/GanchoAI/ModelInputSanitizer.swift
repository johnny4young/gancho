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
    public static func sanitized(_ text: String) -> String {
        var output = text
        for pattern in Self.spanPatterns {
            output = pattern.stringByReplacingMatches(
                in: output, range: NSRange(output.startIndex..., in: output),
                withTemplate: placeholder)
        }
        output = Self.assignmentPattern.stringByReplacingMatches(
            in: output, range: NSRange(output.startIndex..., in: output),
            withTemplate: "$1 \(placeholder)")
        return redactingLuhnRuns(in: output)
    }

    // MARK: - Patterns

    /// Whole-span secrets: PEM/PGP blocks, vendor token prefixes, webhooks,
    /// Azure connection secrets, JWTs, bearer credentials. Compiled once; a
    /// pattern that fails to compile is a programmer error caught by tests.
    private static let spanPatterns: [NSRegularExpression] = [
        // PEM and PGP private key blocks (multi-line).
        "-----BEGIN [A-Z ]*PRIVATE KEY-----[\\s\\S]*?-----END [A-Z ]*PRIVATE KEY-----",
        "-----BEGIN PGP PRIVATE KEY BLOCK-----[\\s\\S]*?-----END PGP PRIVATE KEY BLOCK-----",
        // Vendor-prefixed API tokens (OpenAI/Stripe, GitHub, Slack, AWS, Google, npm).
        "\\b(?:sk|pk|rk)-[A-Za-z0-9_-]{8,}\\b",
        "\\b(?:sk|rk)_(?:live|test)_[0-9A-Za-z]{10,}\\b",
        "\\b(?:gh[pousr]_[0-9A-Za-z]{20,}|github_pat_[0-9A-Za-z_]{20,})\\b",
        "\\bxox[a-z]-[A-Za-z0-9-]{10,}\\b",
        "(?:https?://)?hooks\\.slack\\.com/services/T[0-9A-Z]{5,}/B[0-9A-Z]{5,}/[0-9A-Za-z]{10,}",
        "\\b(?:AKIA|ASIA)[0-9A-Z]{16}\\b",
        "\\bAIza[0-9A-Za-z_-]{35}\\b",
        "\\bnpm_[0-9A-Za-z]{36}\\b",
        "(?i)\\b(?:AccountKey|SharedAccessKey)\\s*=\\s*[0-9A-Za-z+/=]{40,}",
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
}
