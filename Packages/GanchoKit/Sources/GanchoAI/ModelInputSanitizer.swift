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
        var redaction = Redaction(text)
        for pattern in Self.spanPatterns {
            redaction.replace(pattern) { match, _ in (match.range, placeholder) }
        }
        redaction.replace(Self.assignmentPattern) { match, _ in
            let valueStart = NSMaxRange(match.range(at: 1))
            let value = NSRange(
                location: valueStart, length: NSMaxRange(match.range) - valueStart)
            return (value, " \(placeholder)")
        }
        redaction.replace(Self.digitRunPattern) { match, text in
            let digits = text.substring(with: match.range).filter(\.isNumber)
            return CardNumberValidator.isValid(digits) ? (match.range, placeholder) : nil
        }
        return redaction.text
    }

    /// Text being redacted, with its stripped reading kept in step.
    private struct Redaction {
        private(set) var text: String
        private var stripped: JoiningScalars.StrippedText?

        init(_ text: String) {
            self.text = text
            stripped = JoiningScalars.strip(from: text)
        }

        /// Reads the stripped text first, so a raw match on the head of a split
        /// secret never strands its tail, then the raw text.
        mutating func replace(
            _ pattern: NSRegularExpression,
            edit: (NSTextCheckingResult, NSString) -> (range: NSRange, text: String)?
        ) {
            if let stripped {
                let edits = Self.edits(pattern, in: stripped.text, edit: edit)
                apply(edits.map { (stripped.rawRange(for: $0.range), $0.text) })
            }
            apply(Self.edits(pattern, in: text, edit: edit))
        }

        private static func edits(
            _ pattern: NSRegularExpression, in text: String,
            edit: (NSTextCheckingResult, NSString) -> (range: NSRange, text: String)?
        ) -> [(range: NSRange, text: String)] {
            let source = text as NSString
            return pattern.matches(in: text, range: NSRange(location: 0, length: source.length))
                .compactMap { edit($0, source) }
        }

        private mutating func apply(_ edits: [(range: NSRange, text: String)]) {
            guard !edits.isEmpty else { return }
            let output = NSMutableString(string: text)
            // Back to front so earlier ranges stay valid.
            for edit in edits.reversed() {
                output.replaceCharacters(in: edit.range, with: edit.text)
            }
            text = output as String
            if stripped != nil { stripped = JoiningScalars.strip(from: text) }
        }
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
}
