import Foundation
import GanchoKit
import Testing

@testable import GanchoAI

/// 30+ sanitized secret patterns (no real credentials — shapes only) plus
/// the negatives that keep everyday clips out of the secret bucket.
@Suite("SensitiveDataDetector — pattern suite")
struct SensitiveDataDetectorTests {
    let detector = SensitiveDataDetector()

    static let secrets: [(String, SensitiveDataDetector.Category)] = [
        // Credit cards (Luhn-valid), bare and embedded
        ("4111 1111 1111 1111", .creditCard),
        ("4111-1111-1111-1111", .creditCard),
        ("378282246310005", .creditCard),
        ("card on file: 5555 5555 5555 4444 exp 09/27", .creditCard),
        // Networks beyond Visa/Mastercard/Amex: Mir, Hipercard, Elo, Troy, RuPay
        ("2200123456789019", .creditCard),
        ("6062821234567890", .creditCard),
        ("6363681234567894", .creditCard),
        ("9792123456789018", .creditCard),
        ("8170123456789012", .creditCard),
        // Glued to letters, as in "No.", "cc", or an expiry suffix
        ("No4111111111111111", .creditCard),
        ("cc4111111111111111", .creditCard),
        ("4111111111111111exp1226", .creditCard),
        // AWS
        ("AKIAIOSFODNN7EXAMPLE", .awsAccessKey),
        ("ASIAY34FZKBOKMUTVV7A", .awsAccessKey),
        ("export AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE", .awsAccessKey),
        ("aws_secret_access_key = wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", .awsSecretKey),
        // Stripe (secret/restricted only — publishable keys are public)
        ("sk_live_4eC39HqLyjWDarjtT1zdp7dc", .stripeSecretKey),
        ("sk_test_4eC39HqLyjWDarjtT1zdp7dc", .stripeSecretKey),
        ("rk_live_4eC39HqLyjWDarjtT1zdp7dc", .stripeSecretKey),
        // GitHub
        ("ghp_abcdefghijklmnopqrstuvwxyz0123456789", .githubToken),
        ("gho_abcdefghijklmnopqrstuvwxyz0123456789", .githubToken),
        ("token: ghs_abcdefghijklmnopqrstuvwxyz0123456789", .githubToken),
        ("github_pat_11ABCDEFG0123456789_abcdefghijklmnopqrstuv", .githubToken),
        // Slack
        ("xoxb-123456789012-abcdefghijklmnop", .slackToken),
        ("xoxp-2-123456789012-abcdefghijklmnop", .slackToken),
        // Slack incoming webhook (the URL IS the credential). The host literal
        // is split so this synthetic fixture is not a contiguous webhook URL in
        // the source — GitHub push-protection flags the shape even when the
        // token is fake; the concatenated runtime value still exercises the
        // detector regex.
        (
            "https://hooks.slack." + "com/services/T00000000/B00000000/XXXXXXXXXXXXXXXXXXXXXXXX",
            .slackWebhookURL
        ),
        // Google API key (fixed AIza prefix + 35 chars), bare and embedded. The
        // key is split mid-literal so the source carries no contiguous scannable
        // key; the concatenated runtime value still exercises the detector.
        ("AIzaSyDaGmWKa4JsXZ" + "-HjGw7ISLn-3namBGewQe", .googleAPIKey),
        (
            "curl 'https://maps.example/api?key=AIzaSyDaGmWKa4JsXZ" + "-HjGw7ISLn-3namBGewQe'",
            .googleAPIKey
        ),
        // GCP service-account JSON (file shape, even without the PEM block)
        ("{\"type\": \"service_account\", \"project_id\": \"demo-project\"}", .gcpServiceAccount),
        // OpenAI-style keys (sk- with hyphens — distinct from Stripe's sk_).
        // Split mid-literal so no contiguous key sits in the source.
        ("sk-proj-abc123DEF456" + "ghi789JKL012mno345PQR678", .openAIKey),
        ("OPENAI_API_KEY=sk-abcdefghijkl" + "mnopqrstuvwxyz123456", .openAIKey),
        ("sk-ant-api03-AbCdEfGhIjKl" + "MnOpQrStUvWx-Yz0123456789_AbCd", .openAIKey),
        ("sk-or-v1-" + "0a1b2c3d4e5f6071" + "8293a4b5c6d7e8f9" + "0a1b2c3d4e5f6071", .openAIKey),
        // npm automation token (split mid-literal)
        ("npm_AbCdEfGhIjKlMnOp" + "QrStUvWxYz0123456789", .npmToken),
        // Azure connection strings (AccountKey / SharedAccessKey values)
        (
            "DefaultEndpointsProtocol=https;AccountName=acct;"
                + "AccountKey=abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOP0123456789+/==;"
                + "EndpointSuffix=core.windows.net",
            .azureConnectionString
        ),
        (
            "Endpoint=sb://demo.servicebus.windows.net/;SharedAccessKeyName=root;"
                + "SharedAccessKey=AbCdEfGhIjKlMnOpQrStUvWxYz0123456789+AbCdEf=",
            .azureConnectionString
        ),
        // Authorization headers / bearer credentials. Bearer values are split
        // mid-literal so the source carries no contiguous scannable token.
        (
            "Authorization: Bearer eyJhbGci" + "OiJIUzI1NiJ9.payload.signature",
            .authorizationHeader
        ),
        ("curl -H 'Authorization: Basic " + "dXNlcjpwYXNzd29yZA=='", .authorizationHeader),
        ("Bearer " + "AbCdEfGhIjKlMnOpQrStUvWx123456", .authorizationHeader),
        // PEM private keys (all header variants)
        ("-----BEGIN PRIVATE KEY-----\nMIIEvg==\n-----END PRIVATE KEY-----", .pemPrivateKey),
        (
            "-----BEGIN RSA PRIVATE KEY-----\nMIIEvg==\n-----END RSA PRIVATE KEY-----",
            .pemPrivateKey
        ),
        ("-----BEGIN EC PRIVATE KEY-----\nMHcCAQ==\n-----END EC PRIVATE KEY-----", .pemPrivateKey),
        (
            "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaA==\n-----END OPENSSH PRIVATE KEY-----",
            .pemPrivateKey
        ),
        ("-----BEGIN ENCRYPTED PRIVATE KEY-----\nMIIC2w==", .pemPrivateKey),
        // PGP private-key block (not a PEM header variant)
        (
            "-----BEGIN PGP PRIVATE KEY BLOCK-----\nlQdGBGXk\n-----END PGP PRIVATE KEY BLOCK-----",
            .pgpPrivateKey
        ),
        // Passwords by context
        ("password: hunter2-is-bad", .probablePassword),
        ("PASSWORD=Sup3r$ecret!", .probablePassword),
        ("pwd: n0t-Th1s-0ne!", .probablePassword),
        ("contraseña: MiClave#2026", .probablePassword),
        ("passphrase = correct-horse-battery", .probablePassword),
        ("DB_PASSWORD=Sup3r$ecret!", .probablePassword),
        ("dbPassword: Sup3r$ecret!", .probablePassword),
        ("export PGPASSWORD=hunter2hunter2", .probablePassword),
        ("dbpassword=hunter2hunter2", .probablePassword),
        ("rootpassword: hunter2hunter2", .probablePassword),
        ("DBPassword: hunter2hunter2", .probablePassword),
        ("MySQLPassword: hunter2hunter2", .probablePassword),
        ("https://admin:Sup3r$ecret1@example.com/api", .probablePassword),
        ("API_URL=https://admin:S3cr3tPa55!@api.example.com", .probablePassword),
        // Padded base64: the trailing `=` is padding, not a NAME=value pair.
        ("QWxhZGRpbjpvcGVuU2VzYW1lMTIz==", .probablePassword),
        ("QWxhZGRpbjpvcGVuU2VzYW1lMTIzNA=", .probablePassword),
        // Passwords by shape (4 char classes + entropy)
        ("Xk9#mP2$vL5@qR8w", .probablePassword),
        ("J7!nF4&hT1*sW6^zB3%", .probablePassword),
        ("aB3$dE6&gH9(kM2)", .probablePassword),
        // Long single-class high-entropy secret (32-char base32 TOTP seed
        // shape). Split mid-literal so no contiguous secret-shaped token sits
        // in the source.
        ("Q2W3E4R5T6Y7UABC" + "DFGHIJKLMNOPSVXZ", .probablePassword)
    ]

    @Test("Detects sanitized secret shapes", arguments: Self.secrets)
    func detects(input: String, expected: SensitiveDataDetector.Category) {
        #expect(detector.detect(input) == expected, "input: \(input)")
    }

    static let cleanInputs: [String] = [
        "meet me at the coffee shop at 3pm",
        "https://example.com/article?id=42",
        "user@example.com",
        "550e8400-e29b-41d4-a716-446655440000",
        "func capture() -> String { return x }",
        "the word password appears in this sentence",
        "4111 1111 1111 1112",  // fails Luhn
        "pk_live_4eC39HqLyjWDarjtT1zdp7dc",  // publishable key is public
        "lowercaseonlytoken",  // one char class
        "SHORT#a1",  // too short for the shape route
        "9400 1118 9922 3857 2418 99",  // USPS tracking, not a card (no Luhn)
        "the bearer of this letter deserves respect",  // prose "bearer", no token
        "npm_install failed with exit code 1",  // npm_ prefix, not a 36-char token
        "sk-learn is my favorite python package",  // sk- prefix, token too short
        "-----BEGIN PGP PUBLIC KEY BLOCK-----\nmQENBGXk",  // public block is public
        "https://hooks.slack.com/services/about",  // webhook docs URL, no T/B/token path
        "the quick brown fox jumps over the lazy dog by the river",  // long prose, spaces
        "aaaabbbbccccddddeeeeffffgggg",  // long single-class token, low entropy
        // Shell/sudoers/env/code false-positive regressions
        "echo \"${USER} ALL=(ALL) NOPASSWD: /sbin/shutdown\" | sudo tee /etc/sudoers.d/runner",
        "PWD=/Users/alex/Personal/github/gancho",
        "OLDPWD=/Users/alex/Personal",
        "passwd: /etc/passwd",
        "password=${DB_PASS}",
        "password: ${{ secrets.NPM_TOKEN }}",
        "password: <your-password>",
        "password: changeme",
        "password: ********",
        "password = req.body.password",
        "password = process.env.DB_PASSWORD",
        "password = getPassword()",
        // Public structured single-token strings with mixed case + digits + symbols
        "https://youtu.be/dQw4w9WgXcQ",
        "https://github.com/Johnny4Young/gancho/pull/437",
        "https://company.atlassian.net/browse/PLAT-1234",
        "/Users/Alex/Downloads/Xcode_26.6.xip",
        "Alex4Doe@example.com",
        "ghcr.io/CirrusLabs/macos-tahoe:26.6",
        "AppModel+UITestSeeds2.swift",
        // Luhn-valid Unix ms timestamps and identifier-embedded digits
        "1700000000004",
        "media_1700000000004_a0594457.jpg",
        "build_4170000000000006_arm64.log",
        // Kebab-case identifiers starting with sk-
        "sk-authentication-middleware-v2",
        "sk-proj-feature-branch-cleanup-v2"
    ]

    @Test("Everyday clips stay clean", arguments: Self.cleanInputs)
    func negatives(input: String) {
        #expect(detector.detect(input) == nil, "input: \(input)")
    }

    @Test(
        "A non-card number cannot hide a later card",
        arguments: [
            "order 1234 5678 9012 3456; card 4111 1111 1111 1111",
            "order 1234567890123456\ncard 378282246310005",
            "📦 1234-5678-9012-3456; invalid 4111 1111 1111 1112; card 5555-5555-5555-4444"
        ])
    func cardAfterNonCard(input: String) {
        #expect(detector.detect(input) == .creditCard)
    }

    @Test(
        "A card glued to a CVV, a short prefix or a phone number is still found",
        arguments: [
            "4111 1111 1111 1111 123",
            "4111111111111111 123",
            "5555-5555-5555-4444 737",
            "Tel 555 1234 4111 1111 1111 1111",
            "acct 12 4111 1111 1111 1111",
            "+1 555 123 4567 4111 1111 1111 1111",
            "3782 822463 10005 1234"
        ])
    func cardInsideLongerRun(input: String) {
        #expect(detector.detect(input) == .creditCard, "input: \(input)")
    }

    @Test(
        "A card printed in an unusual grouping is still found",
        arguments: [
            "41111111 11111111",
            "4111 11111111 1111",
            "4 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1",
            "41111111 11111111 0000 0000"
        ])
    func cardInUnusualGrouping(input: String) {
        #expect(detector.detect(input) == .creditCard, "input: \(input)")
    }

    @Test(
        "Phone numbers, order ids, dates and number lists stay clean",
        arguments: [
            "+1 (555) 123-4567",
            "555-123-4567",
            "+44 20 7946 0958",
            "+1 415 555 0132 ext 4410",
            "Call 1-800-555-0199 or 1-800-555-0123",
            "Order #2024-0001-2345-6789",
            "Order ID 112-4589631-7745210",
            "Invoice 2026 0042 7781 1290 shipped",
            "PO 4500012345 line 0010 qty 120",
            "2024-01-15 2024-02-15 2024-03-15",
            "1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20"
        ])
    func groupedNonCardsStayClean(input: String) {
        #expect(detector.detect(input) == nil, "input: \(input)")
    }

    @Test("Several invalid card-shaped numbers stay clean")
    func nonCardNumbersStayClean() {
        #expect(
            detector.detect("order 1234 5678 9012 3456; reference 4111 1111 1111 1112") == nil)
    }

    @Test("A rejected password-like line does not hide a real password later in the clip")
    func rejectedContextDoesNotHideLaterSecret() {
        let script = """
            echo "${USER} ALL=(ALL) NOPASSWD: /sbin/shutdown"
            PWD=/Users/alex/Personal/github/gancho
            DB_PASSWORD=Sup3r$ecret!
            """
        #expect(detector.detect(script) == .probablePassword)
    }

    @Test("The shared secret-name prefix is bounded, so long kebab or snake runs stay linear")
    func compoundPrefixIsBounded() {
        let unbounded = #"[*+]|\{[0-9]+,\}"#
        #expect(
            SecretNamePattern.compoundPrefix.range(of: unbounded, options: .regularExpression)
                == nil)
        #expect(
            detector.detect("MY_APP_PRIMARY_DATABASE_PASSWORD=hunter2hunter2") == .probablePassword)
    }

    @Test("Disabling a category group skips only that group")
    func disabledGroupPolicy() {
        var policy = SecretDetectionPolicy.default
        policy.setGroup(.passwords, enabled: false)
        #expect(detector.detect("PASSWORD=Sup3r$ecret!", policy: policy) == nil)
        #expect(detector.detect("AKIAIOSFODNN7EXAMPLE", policy: policy) == .awsAccessKey)
    }

    @Test("Concealment ignores every toggle; only a Not a secret exception relaxes it")
    func concealment() {
        let jwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9" + ".eyJzdWIiOiIxMjMifQ.c2lnbmF0dXJl"
        #expect(detector.shouldConceal("DB_PASSWORD=Sup3r$ecret!"))
        #expect(detector.shouldConceal("4111 1111 1111 1111"))
        #expect(detector.shouldConceal(jwt))
        #expect(!detector.shouldConceal("plain words about lunch"))

        var allowed = SecretDetectionPolicy(exceptionKey: .testKey)
        allowed.allow(fullText: "4111 1111 1111 1111", matchedFragments: ["4111111111111111"])
        #expect(!detector.shouldConceal("4111-1111-1111-1111", policy: allowed))

        var chipsOff = SecretDetectionPolicy.default
        for group in SecretDetectionGroup.allCases { chipsOff.setGroup(group, enabled: false) }
        #expect(detector.shouldConceal("4111 1111 1111 1111", policy: chipsOff))
        #expect(detector.shouldConceal("DB_PASSWORD=Sup3r$ecret!", policy: chipsOff))
        #expect(detector.shouldConceal("AKIAIOSFODNN7EXAMPLE", policy: chipsOff))
    }

    @Test("Allowing a private key never allows another key with the same header")
    func fixedHeaderFragmentsDoNotAllowOtherKeys() {
        let header = "-----BEGIN PRIV" + "ATE KEY-----\n"
        let footer = "\n-----END PRIV" + "ATE KEY-----"
        let first = header + "MIIEvAIBADANBgkqhkiG9w0BAQEFAASC" + footer
        let second = header + "MIIEvQIBADANBgkqhkiG9w0BAQEFAASD" + footer
        var policy = SecretDetectionPolicy(exceptionKey: .testKey)
        policy.allow(
            fullText: first, matchedFragments: detector.allFindings(first).map(\.matchedFragment))
        #expect(detector.detect(first, policy: policy) == nil)
        #expect(detector.detect(second, policy: policy) == .pemPrivateKey)
    }

    @Test("Allowing a clip remembers both the full text and triggering fragment, not other secrets")
    func exceptionAllowsTextAndFragmentWithoutBlindingOtherSecrets() {
        let original = "echo test\nPASSWORD=Sup3r$ecret!\n"
        let findings = detector.allFindings(original)
        #expect(findings.count == 1)

        var policy = SecretDetectionPolicy(exceptionKey: .testKey)
        policy.allow(fullText: original, matchedFragments: findings.map(\.matchedFragment))

        // Exact re-copy stays clean.
        #expect(detector.detect(original, policy: policy) == nil)
        // Modified script with the same allowed fragment stays clean.
        let modified = "echo updated\nPASSWORD=Sup3r$ecret!\n"
        #expect(detector.detect(modified, policy: policy) == nil)
        // Adding a NEW real secret on another line is still caught.
        let withNewSecret = modified + "export AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE\n"
        #expect(detector.detect(withNewSecret, policy: policy) == .awsAccessKey)
    }
}

@Suite("Sensitive masking + ingestion decoration")
struct SensitiveMaskingTests {
    @Test("Masked preview is bullets + last 4, never the secret")
    func maskShape() {
        let masked = SensitiveMasking.maskedPreview(for: "sk_live_4eC39HqLyjWDarjtT1zdp7dc")
        #expect(masked == "●●●● p7dc")
        #expect(!masked.contains("sk_live"))
    }

    @Test("Short secrets mask entirely — no last-4 reveal of an OTP or PIN")
    func shortSecretsMaskFully() {
        #expect(SensitiveMasking.maskedPreview(for: "483921") == "●●●●")
        #expect(SensitiveMasking.maskedPreview(for: "483 921") == "●●●●")
        #expect(SensitiveMasking.maskedPreview(for: "Sup3r$e!") == "●●●●")
    }

    @Test("Multiline secrets (PEM) mask entirely")
    func pemMasksFully() {
        let masked = SensitiveMasking.maskedPreview(
            for: "-----BEGIN PRIVATE KEY-----\nMIIEvg==\n-----END PRIVATE KEY-----")
        #expect(masked == "●●●●")
    }

    @Test("Decoration flags, masks, re-kinds, and sets the short expiry")
    func decoration() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let raw = "ghp_abcdefghijklmnopqrstuvwxyz0123456789"
        let item = ClipItem(kind: .text, preview: raw, contentHash: "h")

        let decorated = SensitiveIngestionPolicy.decorate(
            item, finding: .githubToken, originalText: raw, sensitiveLifetime: 600, now: now)

        #expect(decorated.isSensitive)
        #expect(decorated.kind == .secret)
        #expect(decorated.preview == "●●●● 6789")
        #expect(decorated.expiresAt == now.addingTimeInterval(600))
    }

    @Test("Cards keep their kind; clean clips pass through untouched")
    func cardAndCleanPaths() {
        let card = ClipItem(kind: .creditCard, preview: "4111…", contentHash: "h")
        let decoratedCard = SensitiveIngestionPolicy.decorate(
            card, finding: .creditCard, originalText: "4111 1111 1111 1111")
        #expect(decoratedCard.kind == .creditCard)
        #expect(decoratedCard.isSensitive)
        #expect(decoratedCard.preview == "●●●● 1111")

        let clean = ClipItem(kind: .text, preview: "hello", contentHash: "h2")
        let untouched = SensitiveIngestionPolicy.decorate(
            clean, finding: nil, originalText: "hello")
        #expect(untouched == clean)
    }

    @Test("Credential URLs over 64 chars, DB/broker URIs, and KEY=url assignments are detected")
    func credentialURLsBeyondLengthCapAndDBSchemes() {
        let detector = SensitiveDataDetector()
        let samples = [
            "https://admin:Sup3r$ecretPassword123@production-api.my-company.example.com/v2/webhooks",
            "API_URL=https://admin:mysecretpassword@api.example.com/v1",
            "postgres://admin:supersecretpass@db.internal.example.com:5432/app",
            "postgresql://admin:supersecretpass@db.local/app",
            "mysql://root:supersecretpass@mysql.local/shop",
            "mongodb+srv://appuser:supersecretpass@cluster0.example.mongodb.net/prod",
            "redis://default:supersecretpass@cache.internal.local:6379/0",
            "amqps://worker:supersecretpass@broker.internal.local:5671/vhost",
            // URLComponents can't parse these.
            "mongodb://u:Sup3rSecret!@h1:27017,h2:27017/db",
            "postgresql://admin:Sup3r#secretPass@db/app",
            "postgres://admin:Sup3r/secretPass@db/app"
        ]
        for sample in samples {
            #expect(
                detector.detect(sample) == .probablePassword,
                "Expected credential URL to be detected: \(sample)")
        }

        // Public DB/HTTP URLs without credentials or with placeholder passwords stay clean.
        #expect(detector.detect("postgres://db.internal.example.com:5432/app") == nil)
        #expect(detector.detect("https://admin:changeme@example.com/v1") == nil)
    }

    @Test("Credential URLs are detected behind export, quotes, and inside multi-line .env blocks")
    func credentialURLsInExportQuotedAndEnvBlocks() {
        let detector = SensitiveDataDetector()
        let samples = [
            "export DATABASE_URL=postgres://admin:supersecretpass@db/app",
            "export DATABASE_URL=\"postgres://admin:supersecretpass@db/app\"",
            "export DATABASE_URL='postgres://admin:supersecretpass@db/app'",
            "DATABASE_URL=\"postgres://admin:supersecretpass@db/app\"",
            "PORT=3000\nDATABASE_URL=postgres://admin:supersecretpass@db/app\nDEBUG=true",
            "PORT=3000\r\nexport DATABASE_URL=\"postgres://admin:supersecretpass@db/app\"\r\nDEBUG=true"
        ]
        for sample in samples {
            #expect(
                detector.detect(sample) == .probablePassword,
                "Expected credential URL to be detected: \(sample)")
        }

        let clean = [
            "export REDIS_URL=redis://cache:6379",
            "PORT=3000\nREDIS_URL=redis://cache:6379\nHOMEPAGE=https://example.com\nDEBUG=true",
            "export HOMEPAGE=\"https://example.com\"",
            "PORT=3000\nDEBUG=true\nNODE_ENV=production",
            "export DATABASE_URL=postgres://admin:changeme@db/app",
            "export PATH=/usr/local/bin:$PATH"
        ]
        for sample in clean {
            #expect(detector.detect(sample) == nil, "Expected no detection: \(sample)")
        }
    }

    @Test(
        "A credential URL is detected wherever it sits, and only the URL is matched",
        arguments: [
            ("url: postgres://admin:Pr0dSecret99@db/app", "postgres://admin:Pr0dSecret99@db/app"),
            (
                #""DATABASE_URL": "postgres://admin:Pr0dSecret99@db/app","#,
                "postgres://admin:Pr0dSecret99@db/app"
            ),
            (
                #"DATABASE_URL = "postgres://admin:Pr0dSecret99@db/app""#,
                "postgres://admin:Pr0dSecret99@db/app"
            ),
            ("psql postgres://admin:Pr0dSecret99@db/app", "postgres://admin:Pr0dSecret99@db/app"),
            (
                "docker run -e DATABASE_URL=postgres://admin:Pr0dSecret99@db/app img",
                "postgres://admin:Pr0dSecret99@db/app"
            ),
            (
                "docker run -e 'DATABASE_URL=postgres://admin:Pr0dSecret99@db/app' img",
                "postgres://admin:Pr0dSecret99@db/app"
            ),
            (
                "git clone https://user:s3cretT0ken99@host/repo.git",
                "https://user:s3cretT0ken99@host/repo.git"
            ),
            (
                "see (https://user:s3cretT0ken99@host/repo).",
                "https://user:s3cretT0ken99@host/repo"
            ),
            // A database login counts from four characters.
            ("postgres://app:dev123@db/app", "postgres://app:dev123@db/app"),
            ("redis://:dev123@cache:6379/0", "redis://:dev123@cache:6379/0"),
            // Unencoded reserved characters in the password.
            ("db: postgres://admin:P@ssw0rd99@db/app", "postgres://admin:P@ssw0rd99@db/app"),
            ("db: postgres://admin:P@ss#w0rd/9@db/app", "postgres://admin:P@ss#w0rd/9@db/app"),
            ("https://admin:it's-s3cret-99@host/x", "https://admin:it's-s3cret-99@host/x")
        ])
    func credentialURLsAnywhere(text: String, url: String) {
        let findings = SensitiveDataDetector().allFindings(text)
        #expect(findings.map(\.category) == [.probablePassword], "\(text)")
        #expect(findings.map(\.matchedFragment) == [url], "\(text)")
    }

    @Test(
        "URLs without a real password stay clean in config files, commands and code",
        arguments: [
            "url: postgres://db.internal:5432/app",
            #""REDIS_URL": "redis://cache:6379""#,
            "command: redis-server redis://cache:6379 # ask ops@example.com",
            "image: https://registry.example.com:8443/@scope/pkg",
            "url: postgres://user:pass@host/db",
            "url: postgres://postgres:postgres@localhost:5432/app",
            "url: postgres://admin:changeme@db/app",
            "url: postgres://app:${DB_PASSWORD}@db/app",
            "url: postgres://app:$DB_PASSWORD@db/app",
            "url: postgres://app:<password>@db/app",
            #"dsn = f"postgres://{user}:{password}@{host}/app""#,
            #"let dsn = "postgres://app:\(password)@db/app""#,
            #"dsn := fmt.Sprintf("postgres://%s:%s@db/app", user, pass)"#,
            "https://example.com/users/@me and ssh://git@example.com/repo.git",
            "curl https://user:short@example.com/api"
        ])
    func urlsWithoutARealPasswordStayClean(text: String) {
        #expect(SensitiveDataDetector().allFindings(text).isEmpty, "\(text)")
    }

    @Test(
        "A password with a raw delimiter is detected, bare and as an .env value",
        arguments: ["<", ">", "\"", "`"])
    func credentialURLPasswordsWithRawDelimiters(delimiter: String) {
        let url = "postgres://app:Zk9\(delimiter)mQ2vLx7@db.example.com/main"
        let web = "https://app:Zk9\(delimiter)mQ2vLx7@host.example.com/repo"
        let texts = [
            (url, url), (web, web),
            ("APP_ENV=dev\nDATABASE_URL=\(url)\nDEBUG=1", url),
            ("APP_ENV=dev\r\nexport DATABASE_URL=\(url)\r\n", url)
        ]
        for (text, expected) in texts {
            let findings = SensitiveDataDetector().allFindings(text)
            #expect(findings.map(\.category) == [.probablePassword], "\(text)")
            #expect(findings.map(\.matchedFragment) == [expected], "\(text)")
        }
    }

    @Test(
        "Delimiters around a URL never turn a later @ into a login",
        arguments: [
            "<https://example.com> ops@example.com",
            "<https://example.com:8443>,<ops@example.com>",
            #""https://example.com:8443" owner@example.com"#,
            #"API_URL="http://localhost:3000" # ask ops@example.com"#,
            #"http://localhost:3000,"ops@example.com""#,
            "https://example.com:8443<ops@example.com>",
            #"[{"url":"https://example.com:8443","email":"ops@example.com"}]"#,
            "DATABASE_URL=postgres://app:<password>@db.example.com/main",
            #"DATABASE_URL=postgres://app:"${DB_PASSWORD}"@db.example.com/main"#,
            #"https://oauth2:"$GITLAB_TOKEN"@host.example.com/repo.git"#,
            #"https://example.com","email":"operations@example.com"}]"#,
            "https://example.com<mailto:operations@example.com>",
            #"https://example.com,"mailto:operations@example.com""#,
            "https://oauth2:glpat-<token>@gitlab.com/x.git",
            "https://x-access-token:ghp_<your_token>@github.com/o/r.git",
            "A=1\nREMOTE=https://oauth2:glpat-<token>@gitlab.com/x.git",
            "postgres://db.example.com:5432<ops@example.com>",
            "http://web:3000<ops@example.com>",
            "http://[::1]:3000<ops@example.com>",
            "https://user:pass@example.com<ops@example.com>",
            #"https://user:pass@example.com","mail":"ops@example.com""#,
            #"http://{host}:{port}","mail":"ops@example.com""#,
            "http://localhost:${PORT}<ops@example.com>"
        ])
    func delimitersDoNotInventALogin(text: String) {
        #expect(SensitiveDataDetector().allFindings(text).isEmpty, "\(text)")
    }

    @Test("A delimiter after an @ in the password does not cut the matched URL")
    func rawDelimiterAfterAtKeepsTheWholeURL() {
        let url = "postgres://app:Pass@word<9x@db.example.com/main"
        let findings = SensitiveDataDetector().allFindings("DATABASE_URL=\(url)")
        #expect(findings.map(\.matchedFragment) == [url])
    }

    @Test(
        "The matched URL is never cut inside the password",
        arguments: [
            "https://user:p@ssw0rd99<x7Kq@host.com/repo",
            "postgres://app:<mQ2vLx7aa@db.example.com/main",
            "postgres://app:1234<abcdef@db.example.com/main",
            "postgres://app:12ab<cdefgh@db.example.com/main",
            "redis://:<mQ2vLx7aa@cache.example.com/0",
            "postgres://app:{Zk9<mQ2vLx7@db.example.com/main",
            "postgres://app:%Zk9<mQ2vLx7@db.example.com/main",
            "https://app:aB3dE9fG7hJ2kL5mN8pQ_<token>@host.example.com/repo"
        ])
    func rawDelimiterPasswordShapes(url: String) {
        let findings = SensitiveDataDetector().allFindings("A=1\nURL=\(url)")
        #expect(findings.map(\.matchedFragment) == [url])
    }

    @Test(
        "A delimiter after a login's URL is not part of it",
        arguments: [
            #"https://user:hunter2000@host.com/repo""#,
            #"https://user:hunter2000@host.com/repo","name":"x"}"#,
            "https://user:hunter2000@host.com/repo<mail@example.com>"
        ])
    func delimiterAfterALoginEndsTheURL(text: String) {
        let findings = SensitiveDataDetector().allFindings(text)
        #expect(findings.map(\.matchedFragment) == ["https://user:hunter2000@host.com/repo"])
    }

    @Test("A login that reached a dotted host is not extended")
    func dottedHostEndsTheLogin() {
        let findings = SensitiveDataDetector()
            .allFindings("https://user:hunter2000@host.com<mail@example.com>")
        #expect(findings.map(\.matchedFragment) == ["https://user:hunter2000@host.com"])
    }

    @Test(
        "Punctuation and quotes at the end of a password stay part of it",
        arguments: [
            "postgres://app:$ecretPass9,@db.example.com/main",
            "postgres://app:'$ecretPass9'@db.example.com/main",
            "postgres://app:pass;@db.example.com/main"
        ])
    func passwordPunctuationIsKept(url: String) {
        let findings = SensitiveDataDetector().allFindings("A=1\nDATABASE_URL=\(url)")
        #expect(findings.map(\.matchedFragment) == [url])
    }

    @Test(
        "A raw delimiter password is detected beside other text",
        arguments: [
            "DATABASE_URL=postgres://app:Zk9<mQ2vLx7@db.example.com/main # prod",
            #"DATABASE_URL = "postgres://app:Zk9<mQ2vLx7@db.example.com/main""#,
            #"{"url":"postgres://app:Zk9<mQ2vLx7@db.example.com/main","mail":"a@example.com"}"#,
            "redis://:Zk9<mQ2vLx7@cache.example.com/0"
        ])
    func rawDelimiterPasswordsBesideOtherText(text: String) {
        let findings = SensitiveDataDetector().allFindings(text)
        #expect(findings.map(\.category) == [.probablePassword], "\(text)")
        #expect(
            findings.first?.matchedFragment.hasSuffix("/main") == true
                || findings.first?.matchedFragment.hasSuffix("/0") == true, "\(text)")
    }

    @Test("Allowing one credential URL allows it anywhere, and no other")
    func credentialURLExceptionCoversTheURLOnly() throws {
        let detector = SensitiveDataDetector()
        let finding = try #require(
            detector.detectFinding("DEV_URL=postgres://dev:LocalDevPass1@localhost/app"))
        var policy = SecretDetectionPolicy(exceptionKey: .testKey)
        policy.allow(fullText: "other clip", matchedFragments: [finding.matchedFragment])

        #expect(
            detector.detect("psql postgres://dev:LocalDevPass1@localhost/app", policy: policy)
                == nil)
        #expect(
            detector.detect("psql postgres://dev:RealProdPass9@localhost/app", policy: policy)
                == .probablePassword)
    }

    @Test("An excepted credential URL line never hides another credential URL line")
    func exceptedCredentialURLLineKeepsLaterLinesDetected() {
        let detector = SensitiveDataDetector()
        let text =
            "DEV_URL=postgres://dev:LocalDevPass1@localhost/app\n"
            + "PROD_URL=postgres://admin:RealProdPass9@prod/app"
        let findings = detector.allFindings(text)
        #expect(findings.count == 2)

        var policy = SecretDetectionPolicy(exceptionKey: .testKey)
        policy.allow(fullText: "other clip", matchedFragments: [findings[0].matchedFragment])
        #expect(detector.detect(text, policy: policy) == .probablePassword)
        #expect(detector.shouldConceal(text, policy: policy))
        #expect(detector.allFindings(text, policy: policy).count == 1)
    }

    @Test("A password-context match does not stop the credential URL line scan")
    func contextPasswordDoesNotSkipCredentialURLLines() {
        let detector = SensitiveDataDetector()
        let text =
            "DB_PASSWORD=localdevpass1\n"
            + "DATABASE_URL=postgres://admin:Pr0dSecret99@prod/app"
        let findings = detector.allFindings(text)
        #expect(findings.count == 2)
        #expect(findings.contains { $0.matchedFragment.contains("Pr0dSecret99") })

        var policy = SecretDetectionPolicy(exceptionKey: .testKey)
        policy.allow(fullText: "other clip", matchedFragments: ["DB_PASSWORD=localdevpass1"])
        #expect(detector.detect(text, policy: policy) == .probablePassword)
        #expect(detector.shouldConceal(text, policy: policy))

        // Nothing but credential URLs joins the context matches.
        let plain = "DB_PASSWORD=localdevpass1\nREDIS_URL=redis://cache:6379\nDEBUG=true"
        #expect(detector.allFindings(plain).count == 1)
    }

    @Test("shouldConceal holds bare JWTs even though detect(_:) has no JWT category")
    func shouldConcealHoldsBareJWT() {
        let detector = SensitiveDataDetector()
        let jwt =
            "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9"
            + ".eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkpvaG4gRG9lIn0"
            + ".SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"
        #expect(detector.shouldConceal(jwt, policy: .default))
    }
}

extension SecretExceptionKey {
    /// Fixed key so exception tests never touch the Keychain.
    static let testKey = SecretExceptionKey(bytes: Data(repeating: 7, count: byteCount))!
}
