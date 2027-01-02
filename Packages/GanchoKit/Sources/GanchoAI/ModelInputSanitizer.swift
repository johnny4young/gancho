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
        redacted(text, upTo: text.utf16.count)
    }

    /// The first `length` characters, sanitized. Secrets are matched in the longer
    /// text, since half of one that the cut splits matches no pattern.
    public static func sanitizedPrefix(of text: String, length: Int) -> String {
        let window = String(text.prefix(length + 4_096))
        return redacted(window, upTo: window.prefix(length).utf16.count)
    }

    private static func redacted(_ text: String, upTo end: Int) -> String {
        let source = text as NSString
        var output = ""
        var position = 0
        for range in secretRanges(in: text) where range.location < end {
            output += source.substring(with: NSRange(position..<range.location)) + placeholder
            position = NSMaxRange(range)
        }
        if position < end { output += source.substring(with: NSRange(position..<end)) }
        return output
    }

    /// Every rule reads the original text and overlapping matches are joined, so no
    /// rule can break up a longer secret before another one sees it.
    private static func secretRanges(in text: String) -> [NSRange] {
        let detector = SensitiveDataDetector()
        let vendorRules = detector.detectionRules().filter { $0.category.isWholeSecret }
        let ranges = JoiningScalars.readings(of: text).flatMap { reading -> [NSRange] in
            var found = vendorRules.flatMap { $0.matches(reading).map(\.range) }
            found += SensitiveDataDetector.credentialURLs(in: reading).map(\.range)
            let named =
                detector.authorizationSecretMatches(in: reading)
                + detector.contextPasswordMatches(in: reading.text)
            found += named.map { valueRange(of: $0, in: reading.text) }
            found += spanPatterns.flatMap { reading.matches(of: $0).map(\.range) }
            found += assignedValueRanges(in: reading.text)
            // Luhn-valid card numbers only: order numbers and phone-like runs survive.
            found += reading.cards(longest: true).map(\.range)
            return found.map(reading.rawRange)
        }
        return ranges.sorted { $0.location < $1.location }.reduce(into: []) { joined, range in
            if let last = joined.last, range.location <= NSMaxRange(last) {
                joined[joined.count - 1] = NSUnionRange(last, range)
            } else {
                joined.append(range)
            }
        }
    }

    /// The value sits at the end of a named match, so the header or name before it stays.
    private static func valueRange(of span: MatchedSpan, in text: String) -> NSRange {
        let value = (text as NSString).range(
            of: span.value, options: [.literal, .backwards], range: span.range)
        return value.length > 0 ? value : span.range
    }

    private static func assignedValueRanges(in text: String) -> [NSRange] {
        let source = text as NSString
        let full = NSRange(location: 0, length: source.length)
        return assignmentPattern.matches(in: text, range: full).compactMap { match in
            let opening = match.range(at: 1)
            guard opening.location != NSNotFound else { return match.range(at: 2) }
            let value = quotedValue(after: opening, in: source)
            return value.length >= 8 ? value : nil
        }
    }

    /// Up to a closing quote with a separator after it, else the rest of the line: quotes
    /// nest and double in too many ways to parse, and hiding too much is safe. Scanned by
    /// hand, as a regex that skips escapes runs out of stack on a long value.
    private static func quotedValue(after opening: NSRange, in source: NSString) -> NSRange {
        let start = NSMaxRange(opening)
        let quote = source.character(at: start - 1)
        let line = source.rangeOfCharacter(
            from: .newlines, range: NSRange(start..<source.length))
        let lineEnd = line.location == NSNotFound ? source.length : line.location
        let rest = NSRange(start..<lineEnd)
        guard opening.length == 1 else { return rest }
        var index = start
        while index < lineEnd {
            let character = source.character(at: index)
            let isLast = index + 1 == lineEnd
            if character == quote,
                isLast || separators.contains(source.character(at: index + 1))
            {
                return NSRange(start..<index)
            }
            index += character == 0x5C ? 2 : 1
        }
        return rest
    }

    private static let separators = Set(" \t,;:)}]".utf16)

    // MARK: - Patterns

    /// Whole-span secrets beyond the detector's vendor rules: private key blocks, JWTs,
    /// bearer credentials, and shorter tokens than the detector accepts. Compiled once;
    /// a pattern that fails to compile is a programmer error caught by the unit tests.
    private static let spanPatterns: [TokenPattern] = [
        // PEM and PGP private key blocks (multi-line), to the end of the text when cut short.
        "-----BEGIN [A-Z ]*PRIVATE KEY(?: BLOCK)?-----[\\s\\S]*?"
            + "(?:-----END [A-Z ]*PRIVATE KEY(?: BLOCK)?-----|\\z)",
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

    /// `API_KEY=…`, `password: …`, `{"api_key": "…"}`: up to the opening quote (group 1), or
    /// with the unquoted value (group 2). Only the VALUE is redacted, so the sentence still
    /// reads. Compound names follow `SecretNamePattern`, so `keyword:`, `monkey:`, and
    /// `NOPASSWD:` never match.
    private static let assignmentPattern: NSRegularExpression = {
        let quote = #"\\*["']"#
        // The detector reads the last three names, except where a quote closes them. A bare
        // `key` before a quoted value is an ordinary field, not a secret.
        let name =
            SecretNamePattern.compoundPrefix + "(?:api[_-]?key|secret|token|password|passwd"
            + "|(?:pwd|passphrase|contrase[ñn]a)(?=\(quote)))"
            + #"|[A-Za-z0-9_-]+[_-]key|key(?!s?(?:\#(quote))?\s*[=:]\s*\#(quote))"#
        let value = #"(?:(\#(quote))|([^\s"']{8,}))"#
        // swiftlint:disable:next force_try
        return try! NSRegularExpression(
            pattern: #"(?i)\b(?:\#(name))s?\b(?:\#(quote))?\s*[=:]\s*\#(value)"#)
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
        // A header line, or a match that holds more than the secret: `secretRanges` reads
        // those on its own. A guess from one word's shape would redact ordinary titles.
        case .pemPrivateKey, .pgpPrivateKey, .gcpServiceAccount, .awsSecretKey,
            .authorizationHeader, .creditCard, .probablePassword:
            false
        }
    }
}
