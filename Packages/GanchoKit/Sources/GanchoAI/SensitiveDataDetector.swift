import Foundation
import GanchoKit

/// On-device secret detection: if the user copies an API key by accident,
/// Gancho treats it as a secret — masked preview, short expiry. 100%
/// deterministic, zero network; patterns over CONTAINED text (a key inside
/// a config line still counts, unlike the full-string tier-0 classifier).
public struct SensitiveDataDetector: Sendable {
    public enum Category: String, Sendable, Equatable, CaseIterable {
        case creditCard
        case awsAccessKey
        case awsSecretKey
        case stripeSecretKey
        case githubToken
        case slackToken
        case slackWebhookURL
        case googleAPIKey
        case gcpServiceAccount
        case openAIKey
        case npmToken
        case azureConnectionString
        case authorizationHeader
        case pemPrivateKey
        case pgpPrivateKey
        case probablePassword

        /// User-facing toggle group this category belongs to.
        public var group: SecretDetectionGroup {
            switch self {
            case .awsAccessKey, .awsSecretKey:
                .awsKeys
            case .stripeSecretKey:
                .stripeKeys
            case .githubToken:
                .githubTokens
            case .slackToken, .slackWebhookURL:
                .slackTokens
            case .googleAPIKey, .gcpServiceAccount, .openAIKey, .npmToken,
                .azureConnectionString, .authorizationHeader:
                .otherAPIKeys
            case .pemPrivateKey, .pgpPrivateKey:
                .privateKeys
            case .creditCard:
                .creditCards
            case .probablePassword:
                .passwords
            }
        }

        /// False when the match is a fixed header (a PEM or PGP `BEGIN` line, the
        /// GCP `service_account` type): allowing it would allow every future key.
        public var allowsFragmentException: Bool {
            switch self {
            case .pemPrivateKey, .pgpPrivateKey, .gcpServiceAccount: false
            default: true
            }
        }

        /// Short localized key describing the matched rule (content-free).
        public var title: String {
            switch self {
            case .creditCard: "Credit card"
            case .awsAccessKey: "AWS access key"
            case .awsSecretKey: "AWS secret key"
            case .stripeSecretKey: "Stripe secret key"
            case .githubToken: "GitHub token"
            case .slackToken: "Slack token"
            case .slackWebhookURL: "Slack webhook"
            case .googleAPIKey: "Google API key"
            case .gcpServiceAccount: "GCP service account"
            case .openAIKey: "OpenAI key"
            case .npmToken: "npm token"
            case .azureConnectionString: "Azure connection string"
            case .authorizationHeader: "Authorization header"
            case .pemPrivateKey: "PEM private key"
            case .pgpPrivateKey: "PGP private key"
            case .probablePassword: "Probable password"
            }
        }
    }

    public struct Finding: Sendable, Equatable {
        public let category: Category
        public let matchedFragment: String

        public init(category: Category, matchedFragment: String) {
            self.category = category
            self.matchedFragment = matchedFragment
        }
    }

    public init() {}

    /// First (highest-confidence) category found, or nil for clean text.
    /// Order matters: structured key formats are unambiguous; the entropy
    /// password heuristic runs last because it is the loosest.
    public func detect(
        _ text: String, policy: SecretDetectionPolicy = .default
    ) -> Category? {
        detectFinding(text, policy: policy)?.category
    }

    /// First (highest-confidence) finding honoring the active policy and
    /// user-saved exceptions, or nil for clean text.
    public func detectFinding(
        _ text: String, policy: SecretDetectionPolicy = .default
    ) -> Finding? {
        scan(text, policy: policy, stopAfterFirst: true).first
    }

    /// Every un-allowed finding in `text`. Used when the user marks a clip
    /// "Not a secret" so every triggering span in that clip is remembered.
    public func allFindings(
        _ text: String, policy: SecretDetectionPolicy = .default
    ) -> [Finding] {
        scan(text, policy: policy, stopAfterFirst: false)
    }

    /// Pasteboard and share concealment: a detected secret, an always-masked
    /// kind (a JWT), or a card the user has not allowed. Only "Not a secret"
    /// exceptions relax it; the capture toggle and category chips never do.
    public func shouldConceal(
        _ text: String, policy: SecretDetectionPolicy = .default, kind: ClipContentKind? = nil
    ) -> Bool {
        let policy = policy.exceptionsOnly
        let kind = kind ?? RuleClassifier().classify(text)
        if kind == .creditCard ? policy.masksCard(text) : kind.prefersMaskedPreview { return true }
        return detect(text, policy: policy) != nil
    }

    struct MatchedSpan: Sendable {
        let range: Range<String.Index>
        let normalizedFragment: String?

        init(range: Range<String.Index>, normalizedFragment: String? = nil) {
            self.range = range
            self.normalizedFragment = normalizedFragment
        }
    }

    // Detection order is the policy: strongest structured signals first, then
    // loose password heuristics last. Each rule runs raw first, then stripped,
    // so a loose raw heuristic never preempts a structured obfuscated match.
    private func scan(
        _ text: String, policy: SecretDetectionPolicy, stopAfterFirst: Bool
    ) -> [Finding] {
        guard !policy.isAllowed(fullText: text) else { return [] }
        let stripped = JoiningScalars.strip(from: text)
        var findings: [Finding] = []

        func record(_ category: Category, fragment: String) -> Bool {
            guard !(category.allowsFragmentException && policy.isAllowed(fragment: fragment)) else {
                return false
            }
            findings.append(Finding(category: category, matchedFragment: fragment))
            return stopAfterFirst
        }

        for (group, category, matcher) in detectionRules() where policy.isEnabled(group) {
            var rawRanges: [Range<String.Index>] = []
            for span in matcher(text) {
                rawRanges.append(span.range)
                let fragment =
                    span.normalizedFragment ?? JoiningScalars.slice(text, range: span.range)
                if record(category, fragment: fragment) { return findings }
            }
            guard let stripped else { continue }
            let outerRawRanges = Self.outerSortedRanges(rawRanges)
            for span in matcher(stripped.text) {
                guard
                    let fragment = Self.strippedOnlyFragment(
                        span: span, in: text, stripped: stripped, outerRawRanges: outerRawRanges)
                else { continue }
                if record(category, fragment: fragment) { return findings }
            }
        }
        return findings
    }

    private func detectionRules() -> [(SecretDetectionGroup, Category, (String) -> [MatchedSpan])] {
        [
            (
                .privateKeys, .pemPrivateKey,
                { Self.allMatches(of: Self.pemPrivateKeyPattern, in: $0) }
            ),
            (
                .privateKeys, .pgpPrivateKey,
                { Self.allMatches(of: Self.pgpPrivateKeyPattern, in: $0) }
            ),
            (.awsKeys, .awsAccessKey, { Self.allMatches(of: Self.awsAccessKeyPattern, in: $0) }),
            (.awsKeys, .awsSecretKey, { Self.allMatches(of: Self.awsSecretKeyPattern, in: $0) }),
            (
                .stripeKeys, .stripeSecretKey,
                { Self.allMatches(of: Self.stripeSecretKeyPattern, in: $0) }
            ),
            (.githubTokens, .githubToken, { Self.allMatches(of: Self.githubTokenPattern, in: $0) }),
            (.slackTokens, .slackToken, { Self.allMatches(of: Self.slackTokenPattern, in: $0) }),
            (
                .slackTokens, .slackWebhookURL,
                { Self.allMatches(of: Self.slackWebhookPattern, in: $0) }
            ),
            (
                .otherAPIKeys, .googleAPIKey,
                { Self.allMatches(of: Self.googleAPIKeyPattern, in: $0) }
            ),
            (
                .otherAPIKeys, .gcpServiceAccount,
                { Self.allMatches(of: Self.gcpServiceAccountPattern, in: $0) }
            ),
            (.otherAPIKeys, .openAIKey, { openAIKeyMatches(in: $0) }),
            (.otherAPIKeys, .npmToken, { Self.allMatches(of: Self.npmTokenPattern, in: $0) }),
            (
                .otherAPIKeys, .azureConnectionString,
                { Self.allMatches(of: Self.azureConnectionPattern, in: $0) }
            ),
            (.otherAPIKeys, .authorizationHeader, { authorizationSecretMatches(in: $0) }),
            (.creditCards, .creditCard, { validCardMatches(in: $0) }),
            (.passwords, .probablePassword, { probablePasswordMatches(in: $0) })
        ]
    }
}

// MARK: - Compiled patterns

extension SensitiveDataDetector {
    static func compile(
        _ pattern: String, options: NSRegularExpression.Options = []
    ) -> NSRegularExpression {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern, options: options)
    }

    private static let pemPrivateKeyPattern = compile(
        #"-----BEGIN (RSA |EC |OPENSSH |DSA |ENCRYPTED )?PRIVATE KEY-----"#)
    private static let pgpPrivateKeyPattern = compile(
        #"-----BEGIN PGP PRIVATE KEY BLOCK-----"#)
    private static let awsAccessKeyPattern = compile(
        #"\b(AKIA|ASIA)[0-9A-Z]{16}\b"#)
    private static let awsSecretKeyPattern = compile(
        #"aws_secret_access_key\s*[=:]\s*[0-9A-Za-z/+=]{40}"#, options: .caseInsensitive)
    private static let stripeSecretKeyPattern = compile(
        #"\b(sk|rk)_(live|test)_[0-9a-zA-Z]{10,}\b"#)
    private static let githubTokenPattern = compile(
        #"\b(?:gh[pousr]_[0-9A-Za-z]{36,}|github_pat_[0-9A-Za-z_]{22,})\b"#)
    private static let slackTokenPattern = compile(
        #"\bxox[baprs]-[0-9A-Za-z-]{10,}\b"#)
    // Incoming-webhook URL: possession alone lets anyone post to the
    // workspace, so the URL itself is the credential.
    private static let slackWebhookPattern = compile(
        #"hooks\.slack\.com/services/T[0-9A-Z]{5,}/B[0-9A-Z]{5,}/[0-9A-Za-z]{10,}"#)
    // Google API key: fixed AIza prefix + 35 URL-safe chars.
    private static let googleAPIKeyPattern = compile(
        #"\bAIza[0-9A-Za-z_-]{35}\b"#)
    // GCP service-account JSON — the credential FILE, even when the
    // embedded PEM block was truncated away.
    private static let gcpServiceAccountPattern = compile(
        #""type"\s*:\s*"service_account""#)
    // OpenAI-style keys: `sk-` + optional project/service segment. Distinct
    // from Stripe, which uses `sk_live_`/`sk_test_` (underscores).
    private static let openAIKeyPattern = compile(
        #"\bsk-(proj-|svcacct-|admin-)?([A-Za-z0-9_-]{20,})\b"#)
    private static let npmTokenPattern = compile(
        #"\bnpm_[0-9A-Za-z]{36}\b"#)
    // Azure storage / Service Bus connection strings — AccountKey and
    // SharedAccessKey values are long base64 secrets.
    private static let azureConnectionPattern = compile(
        #"\b(AccountKey|SharedAccessKey)\s*=\s*[0-9A-Za-z+/=]{40,}"#, options: .caseInsensitive)
    private static let authHeaderPattern = compile(
        #"\bauthorization\s*:\s*(?:bearer|basic|token)\s+([A-Za-z0-9\-._~+/=]{8,})"#,
        options: .caseInsensitive)
    private static let bareBearerPattern = compile(
        #"\bbearer\s+([A-Za-z0-9\-._~+/]{20,}=*)"#, options: .caseInsensitive)
    // Context password assignment: the keyword ends a name (`DB_PASSWORD`,
    // `dbPassword`); `NOPASSWD:` and `OLDPWD=` never match.
    private static let passwordContextPattern = compile(
        #"(?:^|[^A-Za-z0-9])("# + SecretNamePattern.compoundPrefix
            + #"(?:password|passwd|pwd|contrase[ñn]a|passphrase))"#
            + #"\s*[:=]\s*("[^"\n]{8,}"|'[^'\n]{8,}'|\S{8,})"#,
        options: .caseInsensitive)

    /// Digit runs with single spaces/dashes between digits. `_` bounds a run so
    /// snake_case names stay out; letters do not, so `cc4111…` still counts.
    private static let digitRunPattern = compile(
        #"(?<![0-9_])[0-9](?:[ -]?[0-9])*(?![0-9_])"#)

    /// A URL with a scheme that can carry a login, wherever it sits in the text.
    /// It ends at whitespace, a double quote, a backtick or an angle bracket. A
    /// single quote ends it only where it closes one, since passwords may hold it.
    private static let credentialURLPattern = compile(
        #"(?<![A-Za-z0-9])(?:"# + loginURLSchemes.joined(separator: "|")
            + #")(?:[^\s"'`<>]++|'(?![\s,;:)\]}]|$))+"#,
        options: .caseInsensitive)
    /// A password slot filled by code: `{password}`, `#{password}`, `[password]`,
    /// `\(password)`, `%s`, `%(password)s`, `%PASSWORD%`.
    private static let templateSlotPattern = compile(
        #"^(?:#?\{.*\}|\[.*\]|\\\(.*\)|%(?:\(\w+\))?[A-Za-z@]|%\w+%)$"#)

    private static let envVarExpansionPattern = compile(#"^\$[A-Za-z_][A-Za-z0-9_]*$"#)
    private static let functionCallPattern = compile(#"^[A-Za-z_][A-Za-z0-9_.]*\(.*\)$"#)
    private static let subscriptAccessPattern = compile(#"^[A-Za-z_][A-Za-z0-9_.]*\[.*\]$"#)
    private static let windowsPathPattern = compile(#"^[A-Za-z]:\\"#)
    private static let emailTokenPattern = compile(#"^[^@\s:/]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$"#)
    private static let containerRefPattern = compile(
        #"^[a-z0-9-]+(?:\.[a-z0-9-]+)+/[A-Za-z0-9._:/@-]+$"#, options: .caseInsensitive)
    private static let filenameTokenPattern = compile(
        #"^[A-Za-z0-9._+-]+\.(?:"#
            + #"swift|ts|tsx|js|jsx|mjs|cjs|go|py|rb|rs|sh|zsh|bash|md|txt|"#
            + #"json|yaml|yml|toml|xml|plist|html|css|scss|png|jpg|jpeg|gif|"#
            + #"webp|svg|pdf|zip|tar|gz|xz|dmg|pkg|xip|app|ipa|log|csv|sql|"#
            + #"xcodeproj|xcstrings)$"#,
        options: .caseInsensitive)

    private static let knownPlaceholders: Set<String> = [
        "changeme", "change_me", "change-me", "placeholder", "redacted", "[redacted]",
        "your_password", "your-password", "your_passphrase", "your-passphrase",
        "your_token", "your-token", "your_access_token", "your-access-token",
        "example_password", "example-password", "example_token", "example-token",
        "insert_password", "replace_me", "replace-me", "undefined", "required",
        "optional", "nullable", "readonly", "password", "passphrase", "contraseña", "contrasena"
    ]

    private static let trailingURLPunctuation = CharacterSet(charactersIn: ")]},;.'\\")
    private static let tokenTrimSet = CharacterSet.whitespacesAndNewlines.subtracting(
        CharacterSet(charactersIn: "\u{200B}"))

    /// Documentation and local-default passwords, only inside a URL: too short or
    /// too common to be anyone's secret there.
    private static let exampleURLPasswords: Set<String> = [
        "pass", "passwd", "pwd", "secret", "token", "user", "username", "admin", "root", "guest",
        "test", "example", "postgres", "mysql", "mypass", "mypassword", "yourpassword",
        "my-secret-pw"
    ]

    private static let codeExpressionPrefixes: [String] = [
        "process.env.", "os.environ", "req.", "request.", "config.", "settings.",
        "self.", "this.", "ctx.", "env.", "params.", "args.", "secrets.", "vault.", "keychain."
    ]

    private static let urlSchemes: [String] = [
        "http://", "https://", "ftp://", "ssh://", "git://", "mailto:", "file://",
        "ws://", "wss://", "s3://", "gs://"
    ]

    /// Database and broker URIs: public only without userinfo, since an `@`
    /// there is a login that URLComponents may fail to parse.
    private static let serviceURISchemes: [String] = [
        "postgres://", "postgresql://", "mysql://", "mongodb://", "mongodb+srv://",
        "redis://", "rediss://", "amqp://", "amqps://"
    ]

    /// Every scheme above that can carry a login, escaped for a regex.
    private static let loginURLSchemes: [String] = (urlSchemes + serviceURISchemes)
        .filter { $0.hasSuffix("://") }
        .map { NSRegularExpression.escapedPattern(for: $0) }
}

// MARK: - Matchers & heuristics

extension SensitiveDataDetector {
    static func allMatches(
        of regex: NSRegularExpression, in text: String
    ) -> [MatchedSpan] {
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            Range(match.range, in: text).map { MatchedSpan(range: $0) }
        }
    }

    /// Rejects kebab/snake slugs like `sk-authentication-middleware-v2` while
    /// keeping real keys (`sk-`, `sk-proj-`, `sk-ant-`, `sk-or-`): a key body is
    /// mixed-case or holds one long alphanumeric run; a slug is short words.
    private func openAIKeyMatches(in text: String) -> [MatchedSpan] {
        let full = NSRange(text.startIndex..., in: text)
        return Self.openAIKeyPattern.matches(in: text, range: full).compactMap { match in
            guard let wholeRange = Range(match.range, in: text),
                let bodyRange = Range(match.range(at: 2), in: text)
            else { return nil }
            let body = text[bodyRange]
            let looksRandom =
                body.contains("-")
                ? body.contains(where: \.isUppercase) && body.contains(where: \.isLowercase)
                    || body.split(whereSeparator: { $0 == "-" || $0 == "_" }).contains {
                        $0.count >= 20 && $0.contains(where: \.isNumber)
                            && $0.contains(where: \.isLetter)
                    }
                : body.contains(where: { $0.isNumber || $0.isUppercase })
            guard looksRandom else { return nil }
            return MatchedSpan(range: wholeRange)
        }
    }

    /// HTTP credential material: an `Authorization:` header line with a
    /// Bearer/Basic/Token credential, or a bare `Bearer <long opaque token>`
    /// (curl snippets). The 20-char floor on the bare form keeps prose that
    /// merely contains the word "bearer" out of the secret bucket.
    private func authorizationSecretMatches(in text: String) -> [MatchedSpan] {
        let full = NSRange(text.startIndex..., in: text)
        var results: [MatchedSpan] = []
        for regex in [Self.authHeaderPattern, Self.bareBearerPattern] {
            for match in regex.matches(in: text, range: full) {
                guard let wholeRange = Range(match.range, in: text),
                    let valueRange = Range(match.range(at: 1), in: text)
                else { continue }
                let value = String(text[valueRange])
                if Self.isPlaceholderValue(value) { continue }
                results.append(MatchedSpan(range: wholeRange))
            }
        }
        return results
    }

    /// Checks every digit run. An order number that fails IIN+Luhn must not
    /// hide a later card, and a card glued to a CVV or a phone prefix must not
    /// hide inside one longer run.
    private func validCardMatches(in text: String) -> [MatchedSpan] {
        var found: [MatchedSpan] = []
        Self.digitRunPattern.enumerateMatches(
            in: text, range: NSRange(text.startIndex..., in: text)
        ) { match, _, _ in
            guard let match, let range = Range(match.range, in: text) else { return }
            if let cardSpan = Self.cardSpan(in: text[range]) {
                found.append(cardSpan)
            }
        }
        return found
    }

    /// Tries the run's longest leading span of 13–19 digits whatever its
    /// grouping (so 8-8 or digit-by-digit layouts stay covered), then every
    /// contiguous span of separator-delimited groups whose digits total 13–19.
    private static func cardSpan(in run: Substring) -> MatchedSpan? {
        let groups = run.split(whereSeparator: { $0 == " " || $0 == "-" })
        var leading = ""
        for group in groups {
            guard leading.count + group.count <= 19 else { break }
            leading += group
            if leading.count >= 13, CardNumberValidator.isValid(leading) {
                return MatchedSpan(
                    range: groups[0].startIndex..<group.endIndex, normalizedFragment: leading)
            }
        }

        let cardShaped = { (group: Substring) in (3...6).contains(group.count) }
        for start in groups.indices {
            var digits = ""
            for end in start..<groups.endIndex {
                if end > start, !cardShaped(groups[end]) || !cardShaped(groups[start]) {
                    break
                }
                digits += groups[end]
                if digits.count > 19 { break }
                if digits.count >= 13, CardNumberValidator.isValid(digits) {
                    return MatchedSpan(
                        range: groups[start].startIndex..<groups[end].endIndex,
                        normalizedFragment: digits)
                }
            }
        }
        return nil
    }

    /// Three routes, all conservative:
    /// 1. Context: "password:"/"pwd ="/"contraseña:" followed by a real value
    ///    (excluding shell paths, env expansions, placeholders, and code exprs).
    /// 2. Shape: a single 12–64 char token using all four character classes
    ///    with high Shannon entropy — excluding URLs, paths, emails, images,
    ///    filenames, and UUIDs.
    /// 3. Shape: a single ≥24 char all-alphanumeric token with very high
    ///    entropy — base32 TOTP seeds, random generator output.
    private func probablePasswordMatches(in text: String) -> [MatchedSpan] {
        let contextMatches = contextPasswordMatches(in: text)
        let urls = Self.credentialURLs(in: text)
        let combined =
            contextMatches
            + urls.filter { url in
                !contextMatches.contains {
                    $0.range.lowerBound <= url.range.lowerBound
                        && url.range.upperBound <= $0.range.upperBound
                }
            }
        if !combined.isEmpty { return combined }

        guard
            let tokenRange = Self.trimmedScalarRange(
                in: text, range: text.startIndex..<text.endIndex,
                trimming: Self.tokenTrimSet)
        else { return [] }
        // Trim U+200B for eligibility checks so edge ZWSP never acts as a 4th
        // character class or defeats prefix/path rules; keep it in tokenRange.
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.contains(where: \.isWhitespace) else { return [] }
        guard (12...64).contains(token.count) else {
            return []
        }
        // Known PUBLIC key formats (Stripe publishable) are high-entropy by
        // design but secret by no definition — masking them is pure noise.
        if token.range(of: #"^pk_(live|test)_"#, options: .regularExpression) != nil {
            return []
        }
        if UUID(uuidString: token) != nil { return [] }
        if Self.isPublicStructuredToken(token) { return [] }

        let classes = [
            token.contains(where: \.isUppercase),
            token.contains(where: \.isLowercase),
            token.contains(where: \.isNumber),
            token.contains { !$0.isLetter && !$0.isNumber }
        ]
        if classes.allSatisfy({ $0 }), shannonEntropy(token) > 3.0 {
            return [MatchedSpan(range: tokenRange)]
        }
        guard token.count >= 24,
            token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
            shannonEntropy(token) > 4.0
        else { return [] }
        return [MatchedSpan(range: tokenRange)]
    }

    private func contextPasswordMatches(in text: String) -> [MatchedSpan] {
        var results: [MatchedSpan] = []
        let full = NSRange(text.startIndex..., in: text)

        for match in Self.passwordContextPattern.matches(in: text, range: full) {
            guard let keyRange = Range(match.range(at: 1), in: text),
                let valueRange = Range(match.range(at: 2), in: text)
            else { continue }
            // Uppercase `PWD=` is POSIX present working directory in shell/env output.
            if String(text[keyRange]) == "PWD" { continue }

            let (cleaned, wasQuoted) = Self.unquoteValue(String(text[valueRange]))
            guard cleaned.count >= 8 else { continue }
            if Self.isNonSecretContextValue(cleaned, wasQuoted: wasQuoted) { continue }

            results.append(MatchedSpan(range: keyRange.lowerBound..<valueRange.upperBound))
        }
        return results
    }

    private static func unquoteValue(_ raw: String) -> (String, Bool) {
        var value = raw
        while value.last == ";" || value.last == "," {
            value.removeLast()
        }
        if value.count >= 2,
            (value.first == "\"" && value.last == "\"")
                || (value.first == "'" && value.last == "'")
        {
            return (String(value.dropFirst().dropLast()), true)
        }
        return (value, false)
    }

    private static func isPlaceholderValue(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`;,"))
        guard !trimmed.isEmpty else { return true }
        if Set(trimmed).count <= 2 { return true }
        let lowered = trimmed.lowercased()
        return knownPlaceholders.contains(lowered)
            || lowered.hasPrefix("your_")
            || lowered.hasPrefix("your-")
    }

    private static func isNonSecretContextValue(_ value: String, wasQuoted: Bool) -> Bool {
        if isPlaceholderValue(value) || isTemplateOrPath(value) { return true }
        let lowered = value.lowercased()
        if lowered.hasPrefix("http://") || lowered.hasPrefix("https://"),
            !isURLWithEmbeddedCredential(value)
        {
            return true
        }
        return !wasQuoted && isCodeExpression(value, lowered: lowered)
    }

    private static func isTemplateOrPath(_ value: String) -> Bool {
        if value.hasPrefix("${") || value.hasPrefix("$(") || value.hasPrefix("{{") {
            return true
        }
        if value.hasPrefix("<"), value.hasSuffix(">") { return true }
        if matches(envVarExpansionPattern, in: value) { return true }
        return value.hasPrefix("/") || value.hasPrefix("./") || value.hasPrefix("../")
            || value.hasPrefix("~/") || matches(windowsPathPattern, in: value)
    }

    private static func isCodeExpression(_ value: String, lowered: String) -> Bool {
        if value.hasPrefix("["), value.hasSuffix("]") { return true }
        if matches(functionCallPattern, in: value) || matches(subscriptAccessPattern, in: value) {
            return true
        }
        return codeExpressionPrefixes.contains { lowered.hasPrefix($0) }
    }

    /// Every credential URL, wherever it sits: YAML and JSON values, spaced
    /// assignments, command arguments. Returns the URL alone, so a "Not a secret"
    /// exception covers that URL and nothing around it.
    private static func credentialURLs(in text: String) -> [MatchedSpan] {
        guard text.contains("://") else { return [] }
        return allMatches(of: credentialURLPattern, in: text).compactMap { span in
            let prefix = text[span.range].prefix(2_048)
            guard
                let trimmed = trimmedScalarRange(
                    in: text, range: prefix.startIndex..<prefix.endIndex,
                    trimming: trailingURLPunctuation)
            else { return nil }
            let url = JoiningScalars.slice(text, range: trimmed)
            return isURLWithEmbeddedCredential(url) ? MatchedSpan(range: trimmed) : nil
        }
    }

    private static func isURLWithEmbeddedCredential(_ token: String) -> Bool {
        let lowered = token.lowercased()
        let isService = serviceURISchemes.contains { lowered.hasPrefix($0) }
        guard
            isService
                || urlSchemes.contains(where: { $0.hasSuffix("://") && lowered.hasPrefix($0) }),
            let password = embeddedPassword(in: token, isService: isService)
        else { return false }
        return !exampleURLPasswords.contains(password.lowercased())
            && !matches(templateSlotPattern, in: password)
            && !isNonSecretContextValue(password, wasQuoted: false)
    }

    /// The URL's password when it is long enough to be one. A database login is
    /// explicit and often short, so four characters count there and eight elsewhere.
    private static func embeddedPassword(in url: String, isService: Bool) -> String? {
        let minimum = isService ? 4 : 8
        if let components = URLComponents(string: url) {
            if let password = components.password {
                if password.count >= minimum { return password }
            } else if !hidesLoginInFragment(
                url, parsedAs: components, isService: isService)
            {
                return nil
            }
        }
        // An unencoded `@`, `#` or `/` in the password breaks the parser or cuts
        // the password short: read the login up to the last `@` before the host.
        guard let scheme = url.range(of: "://") else { return nil }
        let authority = url[scheme.upperBound...]
            .prefix { $0 != "?" && (isService || $0 != "/") }
        guard let at = authority.lastIndex(of: "@") else { return nil }
        let login = authority[..<at]
        guard let colon = login.firstIndex(of: ":") else { return nil }
        let raw = String(login[login.index(after: colon)...])
        let password = raw.removingPercentEncoding ?? raw
        return password.count >= minimum ? password : nil
    }

    /// `user:#pass@host` parses as host `user` and a fragment. No site is written
    /// with an empty port, but `localhost:3000#me@example.com` is a real anchor, so
    /// after a port number a web login also needs a path behind its host.
    private static func hidesLoginInFragment(
        _ url: String, parsedAs components: URLComponents, isService: Bool
    ) -> Bool {
        guard components.path.isEmpty, components.query == nil,
            let hash = url.firstIndex(of: "#")
        else { return false }
        let fragment = url[url.index(after: hash)...]
        let login = fragment.prefix { isService || $0 != "/" }
        guard login.contains("@"), login.last != "@" else { return false }
        return isService || url[..<hash].hasSuffix(":") || login.endIndex < fragment.endIndex
    }

    private static func isPublicStructuredToken(_ token: String) -> Bool {
        if let eq = token.firstIndex(of: "=") {
            let lhs = token[..<eq]
            let rhs = String(token[token.index(after: eq)...])
            if isURLWithEmbeddedCredential(rhs) { return false }
            // A value made only of `=` is base64 padding, not an assignment.
            if !lhs.isEmpty, lhs.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }),
                rhs.contains(where: { $0 != "=" }),
                isNonSecretContextValue(rhs, wasQuoted: false) || isPublicStructuredToken(rhs)
            {
                return true
            }
        }
        let lowered = token.lowercased()
        return urlSchemes.contains(where: { lowered.hasPrefix($0) })
            || (serviceURISchemes.contains(where: { lowered.hasPrefix($0) })
                && !token.contains("@"))
            || matches(emailTokenPattern, in: token)
            || matches(containerRefPattern, in: token)
            || matches(filenameTokenPattern, in: token)
            || isLikelyFilePath(token)
    }

    private static func isLikelyFilePath(_ token: String) -> Bool {
        let startsLikePath =
            token.hasPrefix("/") || token.hasPrefix("~/") || token.hasPrefix("./")
            || token.hasPrefix("../") || matches(windowsPathPattern, in: token)
        guard startsLikePath else { return false }
        let separators = token.count(where: { $0 == "/" || $0 == "\\" })
        guard separators >= 2 else { return false }
        return token.allSatisfy { char in
            char.isLetter || char.isNumber || "._/@+:-\\~".contains(char)
        }
    }

    private static func matches(_ regex: NSRegularExpression, in text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Bits per character; random 4-class tokens land well above 3.
    private func shannonEntropy(_ text: String) -> Double {
        var counts: [Character: Int] = [:]
        for character in text {
            counts[character, default: 0] += 1
        }
        let length = Double(text.count)
        return counts.values.reduce(0) { entropy, count in
            let p = Double(count) / length
            return entropy - p * log2(p)
        }
    }
}

/// Regex prefix for a compound secret name (`DB_PASSWORD`, `dbPassword`,
/// `PGPASSWORD`), shared by detection and model-input redaction. The shell
/// names `NOPASSWD` and `OLDPWD` never qualify.
enum SecretNamePattern {
    static let compoundPrefix = #"(?!(?:NOPASSWD|OLDPWD)\b)[A-Za-z0-9_-]{0,64}"#
}

/// Shared payment-card validation (ISO/IEC 7812 IIN/BIN prefix + length +
/// Luhn checksum) used by the tier-0 classifier, the sensitive detector, and
/// model input sanitization so timestamps and generic numeric IDs stay clean.
enum CardNumberValidator {
    static func isValid(_ digits: String) -> Bool {
        guard (13...19).contains(digits.count), digits.allSatisfy(\.isNumber) else {
            return false
        }
        return matchesCardNetwork(digits) && Luhn.validates(digits)
    }

    private static func matchesCardNetwork(_ digits: String) -> Bool {
        let len = digits.count
        guard let p2 = Int(digits.prefix(2)),
            let p3 = Int(digits.prefix(3)),
            let p4 = Int(digits.prefix(4)),
            let p6 = Int(digits.prefix(6))
        else { return false }

        // Visa
        if digits.first == "4", len == 13 || len == 16 || len == 19 { return true }
        // Mastercard
        if len == 16, (51...55).contains(p2) || (2221...2720).contains(p4) { return true }
        // American Express
        if len == 15, p2 == 34 || p2 == 37 { return true }
        // Discover
        if (16...19).contains(len),
            p4 == 6011 || (644...649).contains(p3) || p2 == 65
                || (622126...622925).contains(p6)
        {
            return true
        }
        // Diners Club
        if (14...19).contains(len),
            (300...305).contains(p3) || p4 == 3095 || p2 == 36 || p2 == 38 || p2 == 39
        {
            return true
        }
        // JCB
        if (16...19).contains(len), (3528...3589).contains(p4) { return true }
        // UnionPay
        if (16...19).contains(len), p2 == 62 { return true }
        // Mir, RuPay/Hipercard (60, 81, 82), Hipercard 3841, Elo 636297/636368, Troy
        if (16...19).contains(len),
            (2200...2204).contains(p4) || p2 == 60 || p2 == 81 || p2 == 82 || p4 == 3841
                || p6 == 636297 || p6 == 636368 || p4 == 9792
        {
            return true
        }
        // Maestro
        if (13...19).contains(len),
            p2 == 50 || (56...58).contains(p2) || p4 == 6304 || p2 == 67
        {
            return true
        }
        return false
    }
}

/// Shared Luhn checksum (cards) — used by `CardNumberValidator`.
enum Luhn {
    static func validates(_ digits: String) -> Bool {
        guard digits.allSatisfy(\.isNumber), !digits.isEmpty else { return false }
        var sum = 0
        for (offset, character) in digits.reversed().enumerated() {
            var digit = character.wholeNumberValue ?? 0
            if offset % 2 == 1 {
                digit *= 2
                if digit > 9 { digit -= 9 }
            }
            sum += digit
        }
        return sum.isMultiple(of: 10)
    }
}

/// Masked rendering policy: previews of sensitive clips NEVER contain the
/// secret — the stored preview is already masked; revealing reads the full
/// content explicitly (optionally behind Touch ID, a UI concern).
public enum SensitiveMasking {
    /// "●●●● 1111" — bullets plus the last 4 non-whitespace characters.
    /// Multiline payloads (PEM blocks) and short values (an OTP, a PIN —
    /// where 4 chars would reveal most of the secret) mask entirely.
    public static func maskedPreview(for text: String) -> String {
        guard !text.contains("\n") else { return "●●●●" }
        let stripped = text.filter { !$0.isWhitespace }
        guard stripped.count > 8 else { return "●●●●" }
        return "●●●● \(String(stripped.suffix(4)))"
    }
}

/// Decorates a freshly classified clip when the detector fires: secret kind,
/// sensitive flag, masked preview, and the short expiry the retention engine
/// enforces (default 10 minutes). Pure — the capture pipelines call it.
public enum SensitiveIngestionPolicy {
    public static func decorate(
        _ item: ClipItem,
        finding: SensitiveDataDetector.Category?,
        originalText: String,
        sensitiveLifetime: TimeInterval = 600,
        now: Date = .now
    ) -> ClipItem {
        guard let finding else { return item }
        var decorated = item
        decorated.isSensitive = true
        decorated.expiresAt = now.addingTimeInterval(sensitiveLifetime)
        decorated.preview = SensitiveMasking.maskedPreview(for: originalText)
        // Cards keep their kind (drives the card icon); everything else
        // becomes a secret.
        if finding != .creditCard {
            decorated.kind = .secret
        }
        return decorated
    }
}
