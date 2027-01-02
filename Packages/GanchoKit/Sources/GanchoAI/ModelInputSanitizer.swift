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
        for rule in SensitiveDataDetector().detectionRules() where rule.category.isWholeSecret {
            redaction.replace { reading in
                rule.matches(reading).map { ($0.range, placeholder) }
            }
        }
        for pattern in Self.spanPatterns {
            redaction.replace { reading in
                reading.matches(of: pattern).map { ($0.range, placeholder) }
            }
        }
        redaction.replace { reading in
            let full = NSRange(location: 0, length: reading.text.utf16.count)
            return Self.assignmentPattern.matches(in: reading.text, range: full).map { match in
                let valueStart = NSMaxRange(match.range(at: 1))
                let value = NSRange(
                    location: valueStart, length: NSMaxRange(match.range) - valueStart)
                return (value, " \(placeholder)")
            }
        }
        // Luhn-valid card numbers only: order numbers and phone-like runs survive.
        redaction.replace { reading in
            reading.cards(longest: true).map { ($0.range, placeholder) }
        }
        return redaction.text
    }

    /// Text being redacted, with its stripped reading kept in step.
    private struct Redaction {
        private(set) var text: String
        private var readings: [JoiningScalars.Reading]

        init(_ text: String) {
            self.text = text
            readings = JoiningScalars.readings(of: text)
        }

        /// Reads the stripped text first, so a raw match on the head of a split
        /// secret never strands its tail, then the raw text.
        mutating func replace(
            _ edits: (JoiningScalars.Reading) -> [(range: NSRange, text: String)]
        ) {
            for stripped in [true, false] {
                guard let reading = readings.first(where: { $0.isStripped == stripped }) else {
                    continue
                }
                let edits = edits(reading)
                guard !edits.isEmpty else { continue }
                let output = NSMutableString(string: text)
                // Back to front so earlier ranges stay valid.
                for edit in edits.reversed() {
                    output.replaceCharacters(in: reading.rawRange(for: edit.range), with: edit.text)
                }
                text = output as String
                readings = JoiningScalars.readings(of: text)
            }
        }
    }

    // MARK: - Patterns

    /// Whole-span secrets beyond the detector's vendor rules: private key blocks, JWTs,
    /// bearer credentials, and shorter tokens than the detector accepts. Compiled once;
    /// a pattern that fails to compile is a programmer error caught by the unit tests.
    private static let spanPatterns: [TokenPattern] = [
        // PEM and PGP private key blocks (multi-line).
        "-----BEGIN [A-Z ]*PRIVATE KEY(?: BLOCK)?-----[\\s\\S]*?"
            + "-----END [A-Z ]*PRIVATE KEY(?: BLOCK)?-----",
        // Short vendor-prefixed tokens (OpenAI-style sk-/pk-/rk-, GitHub, Slack).
        "\\b(?:sk|pk|rk)-[A-Za-z0-9_-]{8,}\\b",
        "\\bghp_[A-Za-z0-9]{20,}\\b",
        "\\bgithub_pat_[A-Za-z0-9_]{20,}\\b",
        "\\bxox[a-z]-[A-Za-z0-9-]{10,}\\b",
        // JWTs (three base64url segments, the first decoding to a JSON header).
        "\\beyJ[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{5,}\\.[A-Za-z0-9_-]{5,}\\b",
        // Bearer / Authorization credentials.
        "\\b(?i:bearer)\\s+[A-Za-z0-9._~+/=-]{16,}"
    ].map { TokenPattern($0) }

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
}

extension SensitiveDataDetector.Category {
    /// Whether the detector's match is the secret itself, safe to redact as it is. Exhaustive
    /// on purpose: a new vendor rule must decide here, so the sanitizer never falls behind.
    fileprivate var isWholeSecret: Bool {
        switch self {
        case .awsAccessKey, .stripeSecretKey, .githubToken, .gitlabToken, .huggingFaceToken,
            .slackToken, .slackWebhookURL, .discordWebhookURL, .googleAPIKey, .openAIKey,
            .npmToken, .azureConnectionString:
            true
        // A header line, an assignment or a loose guess: the sanitizer has its own rules.
        case .pemPrivateKey, .pgpPrivateKey, .gcpServiceAccount, .awsSecretKey,
            .authorizationHeader, .creditCard, .probablePassword:
            false
        }
    }
}
