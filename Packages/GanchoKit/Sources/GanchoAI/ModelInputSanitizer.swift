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
                + detector.contextPasswordMatches(in: reading.text).filter(looksLikeCredential)
            found += named.map { valueRange(of: $0, in: reading.text) }
            found += spanPatterns.flatMap { reading.matches(of: $0).map(\.range) }
            found += assignedValues(in: reading.text)
            // Luhn-valid card numbers only: order numbers and phone-like runs survive.
            found += reading.cards(longest: true).map(\.range)
            return found.map(reading.rawRange)
        }
        guard !ranges.isEmpty else { return [] }
        // A secret with spaces in it cuts an assigned value short, so names read it again as
        // one word: `token=Bearer <secret>!tail` goes whole.
        let filled = NSMutableString(string: text)
        for range in ranges {
            filled.replaceCharacters(in: range, with: String(repeating: "x", count: range.length))
        }
        return joined(
            ranges
                + JoiningScalars.readings(of: filled as String).flatMap { reading in
                    unquotedValues(in: reading.text).map(reading.rawRange)
                })
    }

    private static func joined(_ ranges: [NSRange]) -> [NSRange] {
        ranges.sorted { $0.location < $1.location }.reduce(into: []) { joined, range in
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

    /// `Contraseña: incorrecta.` is prose: a credential is one unquoted word on the same
    /// line, with a digit or a symbol in it. `quotedValue` reads the quoted ones.
    private static func looksLikeCredential(_ span: MatchedSpan) -> Bool {
        !span.fragment.contains(where: \.isNewline)
            && !span.value.contains { $0.isWhitespace || $0 == "\"" || $0 == "'" }
            && !span.value.trimmingCharacters(in: proseEdges).allSatisfy(\.isLetter)
    }

    private static let proseEdges = CharacterSet.punctuationCharacters.union(["`"])

    private static func unquotedValues(in text: String) -> [NSRange] {
        assignmentPattern.matches(in: text, range: NSRange(location: 0, length: text.utf16.count))
            .map { $0.range(at: 1) }
    }

    private static func assignedValues(in text: String) -> [NSRange] {
        let source = text as NSString
        let full = NSRange(location: 0, length: source.length)
        return unquotedValues(in: text)
            + quotedAssignmentPattern.matches(in: text, range: full).compactMap {
                let value = quotedValue(
                    after: $0.range(at: 1), length: source.length, unit: source.character(at:))
                return value.map(\.length) ?? 0 >= 8 ? value : nil
            }
    }

    /// The value up to its closing quote, or nil when it holds spaces: that is a sentence.
    /// Without a closing quote it ends at the first space. Every scan stops at the next
    /// quote or space, or after `closingQuoteReach`, so a long line stays cheap.
    static func quotedValue(
        after opening: NSRange, length: Int, unit: (Int) -> unichar
    ) -> NSRange? {
        let start = NSMaxRange(opening)
        let quote = unit(start - 1)
        let depth = opening.length - 1
        var index = start
        var backslashes = 0
        while index < length {
            let character = unit(index)
            if character == 0x5C {
                backslashes += 1
            } else {
                // `\"` closes what `\"` opened; a longer run is a quote nested in the value.
                if character == quote,
                    depth == 0 ? backslashes.isMultiple(of: 2) : backslashes <= depth
                {
                    return NSRange(start..<(depth == 0 ? index : index - backslashes))
                }
                if isSpace(character) { break }
                backslashes = 0
            }
            index += 1
        }
        let value = NSRange(start..<index)
        for next in index..<min(index + closingQuoteReach, length) {
            let character = unit(next)
            if character == quote { return nil }
            if character == 0x0A { break }
        }
        return value
    }

    static let closingQuoteReach = 1_024

    private static func isSpace(_ character: unichar) -> Bool {
        Unicode.Scalar(character)?.properties.isWhitespace == true
    }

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

    /// `API_KEY=…` / `password: …` assignments — the VALUE is redacted, the
    /// name survives so the sentence still reads. Compound names follow
    /// `SecretNamePattern`, so `keyword:`, `monkey:`, and `NOPASSWD:` never match.
    private static let assignmentPattern: NSRegularExpression = {
        let name =
            SecretNamePattern.compoundPrefix + "(?:api[_-]?key|secret|token|password|passwd)"
            + "|[A-Za-z0-9_-]+[_-]key|key"
        // swiftlint:disable:next force_try
        return try! NSRegularExpression(
            pattern: "(?i)\\b(?:\(name))s?\\b\\s*[=:]\\s*([^\\s\"']{8,})")
    }()

    /// `{"api_key": "` / `TOKEN='`, up to the opening quote. Only names that mean a secret:
    /// quoted text is often a label, so `sort_key` and `key` stay out.
    private static let quotedAssignmentPattern: NSRegularExpression = {
        let name =
            SecretNamePattern.compoundPrefix + "(?:(?:api|access|private|secret|encryption"
            + "|signing|master|auth|ssh|session|client)[_-]?key"
            + "|secret|token|password|passwd|pwd|passphrase|contrase[ñn]a)"
        // swiftlint:disable:next force_try
        return try! NSRegularExpression(
            pattern: #"(?i)\b\#(name)\b(?:\\*["'])?[ \t]*[=:][ \t]*(\\*["'])"#)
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
