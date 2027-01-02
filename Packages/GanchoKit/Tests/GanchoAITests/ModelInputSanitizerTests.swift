import Foundation
import Testing

@testable import GanchoAI

/// The structural pre-model redaction boundary: what the model never sees, it
/// cannot echo. Every rule redacts its target and — just as important — every
/// look-alike survives, because over-redaction silently degrades summaries and
/// titles of ordinary text.
@Suite("Model input sanitizer — structural secret redaction")
struct ModelInputSanitizerTests {
    @Test("Vendor tokens, JWTs, AWS ids, and bearer credentials are redacted")
    func tokens() {
        let cases = [
            "the key is sk-test-gancho-4242424242424242, rotate it",
            "push token ghp_abcdefghijklmnopqrstuv1234567890",
            "slack xoxb-123456789012-abcdefghijkl",
            "aws AKIAIOSFODNN7EXAMPLE id",
            "jwt eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.dQw4w9WgXcQ_signature",
            "Authorization: Bearer abcdef0123456789abcdef0123456789"
        ]
        for text in cases {
            let out = ModelInputSanitizer.sanitized(text)
            #expect(out.contains(ModelInputSanitizer.placeholder), "must redact: \(text)")
        }
        #expect(
            !ModelInputSanitizer.sanitized("sk-test-gancho-4242424242424242")
                .contains("4242"))
    }

    @Test("PEM private key blocks are redacted whole")
    func pemBlocks() {
        let pem = """
            before
            -----BEGIN RSA PRIVATE KEY-----
            MIIEowIBAAKCAQEA0Zx...
            -----END RSA PRIVATE KEY-----
            after
            """
        let out = ModelInputSanitizer.sanitized(pem)
        #expect(!out.contains("MIIEowIBAAKCAQEA0Zx"))
        #expect(out.contains("before") && out.contains("after"))
    }

    @Test("Assignments keep the variable name and lose only the value")
    func assignments() {
        let out = ModelInputSanitizer.sanitized(
            "export STAGING_API_KEY=super$ecretValue99 # rotate")
        #expect(!out.contains("super$ecretValue99"))
        #expect(out.contains("STAGING_API_KEY"), "the name must survive")

        let colon = ModelInputSanitizer.sanitized("password: correcthorsebatterystaple")
        #expect(!colon.contains("correcthorsebatterystaple"))

        let camel = ModelInputSanitizer.sanitized("clientSecret: correcthorsebatterystaple")
        #expect(!camel.contains("correcthorsebatterystaple"))
        #expect(camel.contains("clientSecret"), "the name must survive")

        for name in [
            "authtoken", "accesstoken", "apitoken", "clientsecret", "APIToken", "AWSSecret",
            "NPM_AUTHTOKEN"
        ] {
            let glued = ModelInputSanitizer.sanitized("\(name)=correcthorsebatterystaple")
            #expect(!glued.contains("correcthorsebatterystaple"), "must redact: \(name)")
        }
    }

    @Test("Luhn-valid card runs are redacted; non-validating digit runs survive")
    func luhnRuns() {
        let card = ModelInputSanitizer.sanitized("charge 4242 4242 4242 4242 today")
        #expect(!card.contains("4242 4242 4242 4242"))

        let order = "order number 1234 5678 9012 3456 shipped"  // fails Luhn
        #expect(ModelInputSanitizer.sanitized(order) == order)
    }

    @Test("Ordinary prose, URLs, UUIDs, and near-miss names survive untouched")
    func noOverRedaction() {
        let benign = [
            "meet me at the coffee shop on 5th at 3pm tomorrow",
            "https://developer.apple.com/documentation/foundationmodels",
            "id 550e8400-e29b-41d4-a716-446655440000 created",
            "keyword: analytics dashboard refresh",
            "the monkey: a natural history",
            "echo \"admin ALL=(ALL) NOPASSWD: /sbin/shutdown\"",
            "timestamp 1700000000004 captured",
            "La reunión se movió para el jueves a las 10am",
            "Total: $1,284.50 (includes 8.5% tax)"
        ]
        for text in benign {
            #expect(ModelInputSanitizer.sanitized(text) == text, "must survive: \(text)")
        }
    }

    @Test("Sanitizing is idempotent")
    func idempotent() {
        let once = ModelInputSanitizer.sanitized(
            "key: sk-test-gancho-4242424242424242 and card 4242 4242 4242 4242")
        #expect(ModelInputSanitizer.sanitized(once) == once)

        let obfuscated = ModelInputSanitizer.sanitized(
            "API\u{200B}_KEY=AKIA\u{200B}IOSFODNN7EXAMPLE password: secretvalue\u{0301}")
        #expect(ModelInputSanitizer.sanitized(obfuscated) == obfuscated)
    }

    @Test(
        "Redacts secrets split by joining, combining, and zero-width scalars without prefix leaks")
    func joiningScalarRedaction() {
        let scalars: [Unicode.Scalar] = [
            "\u{00AD}", "\u{200B}", "\u{200C}", "\u{200D}", "\u{FE0F}",
            "\u{0301}", "\u{0600}", "\u{FEFF}", "\u{3164}", "\u{20E3}"
        ]
        for scalar in scalars {
            let s = String(scalar)
            let cases: [(String, String)] = [
                ("sk-proj-abc123\(s)def456ghi789jkl012", "def456ghi789jkl012"),
                ("ghp_abcdef\(s)ghijklmnopqrstuv1234567890", "ghijklmnopqrstuv"),
                ("xox" + "b-123456789012-\(s)abcdefghijkl", "abcdefghijkl"),
                ("AKIA\(s)IOSFODNN7EXAMPLE", "IOSFODNN7EXAMPLE"),
                ("eyJhbGciOiJIUzI1NiJ9.\(s)eyJzdWIiOiIxIn0.dQw4w9WgXcQ_sig", "dQw4w9WgXcQ_sig"),
                ("4242\(s) 4242 4242 4242", "4242"),
                ("API\(s)_KEY=super\(s)SecretValue99", "SecretValue99")
            ]
            for (input, leakedTail) in cases {
                let out = ModelInputSanitizer.sanitized(input)
                #expect(
                    !out.contains(leakedTail),
                    "U+\(String(scalar.value, radix: 16)) leaked in: \(out)")
            }
        }

        let openAI = ModelInputSanitizer.sanitized(
            "sk-svcacct-AbC\u{200B}defghijklmnopqrstuvwxyz1234")
        #expect(!openAI.contains("defghijklmnopqrstuvwxyz"))
        let slack = ModelInputSanitizer.sanitized("xox" + "b-1234567890-\u{200B}abcdefghijkl")
        #expect(!slack.contains("abcdefghijkl"))
        let bearer = ModelInputSanitizer.sanitized(
            "Bearer abcdef0123456789\u{200B}tailSecret99")
        #expect(!bearer.contains("tailSecret99"))

        let brailleBlank = ModelInputSanitizer.sanitized(
            "sk-proj-abc123\u{2800}def456ghi789jkl012")
        #expect(!brailleBlank.contains("def456ghi789jkl012"))
        #expect(brailleBlank == ModelInputSanitizer.placeholder)
    }

    @Test("Handles cross-template overlaps, PEM inner assignments, and preserves adjacent emoji")
    func overlapsAndEmojiPreservation() {
        let overlap = ModelInputSanitizer.sanitized("API\u{200B}_KEY=AKIA\u{200B}IOSFODNN7EXAMPLE")
        #expect(!overlap.contains("IOSFODNN7EXAMPLE"))
        #expect(overlap.contains("API\u{200B}_KEY="))

        let pem =
            "-----BEGIN " + "RSA PRIVATE KEY-----\n"
            + "secret=1234567890\u{200B}value\n"
            + "-----END " + "RSA PRIVATE KEY-----"
        let pemOut = ModelInputSanitizer.sanitized(pem)
        #expect(!pemOut.contains("1234567890"))
        #expect(!pemOut.contains("secret="))

        let withEmoji = "👨‍👩‍👧‍👦 café AKIA\u{200B}IOSFODNN7EXAMPLE 😀"
        let emojiOut = ModelInputSanitizer.sanitized(withEmoji)
        #expect(emojiOut == "👨‍👩‍👧‍👦 café [redacted] 😀")

        let benignUnicode = [
            "cafe\u{0301}",
            "👨‍👩‍👧‍👦",
            "👍🏽",
            "❤️",
            "1⃣.2⃣",
            "\u{200B}\u{200D}\u{FEFF}"
        ]
        for text in benignUnicode {
            #expect(ModelInputSanitizer.sanitized(text) == text, "must survive: \(text)")
        }
    }

    @Test(
        "Redacts a secret an invisible scalar separates from the next word",
        arguments: [
            ("key AKIAIOSFODNN7EXAMPLE\u{200B}Copy it", "AKIAIOSFODNN7EXAMPLE"),
            ("key\u{200B}AKIA\u{200B}IOSFODNN7EXAMPLE saved", "IOSFODNN7EXAMPLE"),
            ("tok ghp_" + "abcdefghijklmnopqrstuvwxyz0123456789\u{200B}_note", "ghp_"),
            ("note\u{200B}password: hunter2hunter", "hunter2hunter"),
            ("Key 1\u{FE0F}\u{20E3}AKIAIOSFODNN7EXAMPLE ok", "AKIAIOSFODNN7EXAMPLE"),
            ("Key 1\u{FE0F}\u{20E3}sk-abcDEF123456789 ok", "sk-abcDEF123456789"),
            ("key\u{200B}\u{20E3}AKIAIOSFODNN7EXAMPLE ok", "AKIAIOSFODNN7EXAMPLE"),
            ("Card 4111 1111 1111 1111\u{200B}12/27 ok", "4111"),
            ("Card\u{200B}4111\u{200B} 1111 1111 1111 ok", "1111")
        ])
    func secretGluedToAWord(text: String, secret: String) {
        #expect(!ModelInputSanitizer.sanitized(text).contains(secret))
    }

    @Test(
        "Redacts a card next to other digits",
        arguments: [
            (
                "Card 4111\u{200B} 1111 1111 1111\u{200B}12/27",
                "Card [redacted]\u{200B}12/27"
            ),
            (
                "Ref 2026\u{200B}4111 1111\u{200B} 1111 1111 ok",
                "Ref 2026\u{200B}[redacted] ok"
            ),
            ("Card 4111 1111 1111 1111 123 ok", "Card [redacted] 123 ok"),
            ("Ref A1 41111111 11111111 ok", "Ref A1 [redacted] ok"),
            ("Ref A1-41111111-11111111 ok", "Ref A1-[redacted] ok"),
            ("Ref a_1 41111111 11111111 ok", "Ref a_1 [redacted] ok"),
            ("Card 1 41111111 11111111 ok", "Card 1 [redacted] ok"),
            ("Ref A-1 41111111 11111111 ok", "Ref A-1 [redacted] ok"),
            ("Ref A1 2 41111111 11111111 ok", "Ref A1 2 [redacted] ok"),
            ("Ref A1 30 4111 1111 1111 1111 ok", "Ref A1 30 [redacted] ok"),
            ("Ref A1 38 5555 5555 5555 4444 ok", "Ref A1 38 [redacted] ok"),
            ("Ref A1 57 4012 8888 8888 1881 ok", "Ref A1 57 [redacted] ok"),
            (
                "Card 1\u{FE0F}\u{20E3}4111\u{200B} 1111 1111 1111 ok",
                "Card 1\u{FE0F}\u{20E3}[redacted] ok"
            ),
            (
                "id 550e8400-e29b-4a12-8123-446655440006 ok",
                "id 550e8400-e29b-4a12-8123-446655440006 ok"
            ),
            ("from 1 20260101 20261231 ok", "from 1 20260101 20261231 ok")
        ])
    func cardNextToDigits(text: String, expected: String) {
        #expect(ModelInputSanitizer.sanitized(text) == expected)
    }

    @Test(
        "Words ending in a key prefix survive; a key after an ideograph does not",
        arguments: [
            ("Gdańsk-Warszawa", "Gdańsk-Warszawa"),
            ("Gdan\u{0301}sk-Warszawa", "Gdan\u{0301}sk-Warszawa"),
            ("Türk-Amerikan", "Türk-Amerikan"),
            ("日本語sk-abcdefgh12345678です", "日本語[redacted]です")
        ])
    func nonASCIINeighbors(text: String, expected: String) {
        #expect(ModelInputSanitizer.sanitized(text) == expected)
    }

    // The prefixes are split so secret scanners do not flag the fixtures.
    private static let alnum36 = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    private static let vendorSecretParts: [[String]] = [
        ["sk", "_live_51AbCdEfGhIjKlMnOpQrStUv"],
        ["rk", "_test_99ZxYwVuTsRqPoNmLkJiHg"],
        ["gho", "_", alnum36],
        ["ghs", "_", alnum36],
        ["ASIA", "IOSFODNN7EXAMPLE"],
        ["AIza", "SyDaGmWKa4JsXZ-HjGw7ISLn_3namBGewQe"],
        ["npm", "_", alnum36],
        ["glpat", "-Ab3dEf6hIj9kLm2nOp5q"],
        ["hf", "_AbCdEfGhIjKlMnOpQrStUvWxYz01234567"],
        ["hooks.slack.com/", "services/T00000000/B00000000/XXXXXXXXXXXXXXXXXXXXXXXX"],
        ["discord.com/api/webhooks/", "123456789012345678/", alnum36],
        ["AccountKey=", "dGVzdGtleWZvcmF6dXJlc3RvcmFnZWNvbm5lY3Rpb25zdHJpbmc="]
    ]

    @Test(
        "Every vendor secret the detector knows is redacted inside ordinary text",
        arguments: vendorSecretParts)
    func vendorSecrets(parts: [String]) {
        let secret = parts.joined()
        #expect(
            ModelInputSanitizer.sanitized("memo before \(secret) memo after")
                == "memo before \(ModelInputSanitizer.placeholder) memo after")
    }

    @Test("A PGP private key block is redacted whole")
    func pgpBlock() {
        let header = "PGP PRIVATE KEY" + " BLOCK-----"
        let text = "note\n-----BEGIN \(header)\nlQOYBGXsecretbody\n-----END \(header)\nend"
        #expect(
            ModelInputSanitizer.sanitized(text)
                == "note\n\(ModelInputSanitizer.placeholder)\nend")
    }

    @Test("A vendor token inside a longer secret never leaves the rest of it visible")
    func compositeSecrets() {
        let tail = ".TAILTAILTAIL"
        for parts in Self.vendorSecretParts.prefix(8) {
            let out = ModelInputSanitizer.sanitized("Bearer " + parts.joined() + tail)
            #expect(out == ModelInputSanitizer.placeholder)
        }
        let jwt = "eyJ" + "hbGciOiJub25lIn0." + "npm" + "_" + Self.alnum36 + ".signature"
        #expect(ModelInputSanitizer.sanitized(jwt) == ModelInputSanitizer.placeholder)
        let named = "glpat" + "-Ab3dEf6hIj9kLm2nOp5q_key=fake-value-1234"
        #expect(!ModelInputSanitizer.sanitized(named).contains("fake-value"))
    }

    @Test("A private key block cut before its end line is redacted to the end")
    func cutKeyBlocks() {
        for kind in ["RSA PRIVATE KEY", "PGP PRIVATE KEY BLOCK"] {
            let text = "note\n-----BEGIN " + kind + "-----\nfakebody\nfakebody"
            #expect(ModelInputSanitizer.sanitized(text) == "note\n[redacted]")
        }
    }

    @Test(
        "Quoted values are redacted up to their closing quote",
        arguments: [
            (#"API_KEY="correct-horse" # rotate"#, #"API_KEY="[redacted]" # rotate"#),
            (#"{"api_key": "correct-horse", "id": 7}"#, #"{"api_key": "[redacted]", "id": 7}"#),
            (#"{"password":"correct\"horse-staple"}"#, #"{"password":"[redacted]"}"#),
            (
                #"{\"token\": \"correct\\\"horse\", \"id\": 7}"#,
                #"{\"token\": \"[redacted]\", \"id\": 7}"#
            ),
            (#"\\\"token\\\": \\\"correct-horse\\\""#, #"\\\"token\\\": \\\"[redacted]\\\""#),
            (
                #"let token = "fake-token-1".lowercased() // keep"#,
                #"let token = "[redacted]".lowercased() // keep"#
            ),
            (
                #"<li data-token="fake-token-1">Total de marzo</li>"#,
                #"<li data-token="[redacted]">Total de marzo</li>"#
            ),
            ("dbPassword='fake-pass' + tail", "dbPassword='[redacted]' + tail"),
            (#""signing_key": "correct-horse""#, #""signing_key": "[redacted]""#),
            (#"{"passphrase": "correct-horse"}"#, #"{"passphrase": "[redacted]"}"#),
            (#"aws_secret_access_key = "fakefakefake""#, #"aws_secret_access_key = "[redacted]""#),
            (#"API_KEY="correct-horse and the rest"#, #"API_KEY="[redacted] and the rest"#)
        ])
    func quotedAssignments(text: String, expected: String) {
        #expect(ModelInputSanitizer.sanitized(text) == expected)
        #expect(ModelInputSanitizer.sanitized(expected) == expected)
    }

    @Test(
        "Headers, password words and logins in URLs are redacted as the detector reads them",
        arguments: [
            ("Authorization: Basic ZmFrZTpmYWtl", "Authorization: Basic [redacted]"),
            ("Authorization: Token fake12345", "Authorization: Token [redacted]"),
            ("pwd=correct-horse-staple", "pwd=[redacted]"),
            ("passphrase: correct-horse-staple", "passphrase: [redacted]"),
            ("contraseña: caballo-correcto", "contraseña: [redacted]"),
            ("open postgres://fake:p%40ss-word@db.example/app now", "open [redacted] now"),
            ("git clone https://fake:correct-horse@example.com/a.git", "git clone [redacted]")
        ])
    func detectorCredentials(text: String, expected: String) {
        #expect(ModelInputSanitizer.sanitized(text) == expected)
        #expect(ModelInputSanitizer.sanitized(expected) == expected)
    }

    @Test(
        "Text that only resembles a credential survives",
        arguments: [
            "PWD=/Users/fake/projects/gancho",
            "pwd: ${DB_PASSWORD}",
            "Basic authentication is on, the token expires soon",
            "https://example.com:8080/a?next=b#me",
            "git@example.com:fake/repo.git",
            #"{"key": "Open the settings window", "name": "Settings"}"#,
            #"{"token": "short", "keyword": "analytics dashboard"}"#,
            #"{"forgot_password": "¿Olvidaste tu contraseña?"}"#,
            #"forgot_password: "¿Olvidaste tu contraseña?""#,
            #"{"primary_key": "customer_id", "sort_key": "created_at"}"#,
            #"{"total_tokens":12345678}"#,
            #"<a translation-key="home" data-key="settings-row-1">Total</a>"#,
            "`Contraseña: incorrecta.` Prueba otra vez",
            "Passphrase: required, ask the admin",
            "Contraseña:\nver-pagina-2",
            #"<input data-password="abc">Total de marzo</input>"#,
            "Release_Notes-V2.1-Final",
            "he said \"the secret is out\" and left"
        ])
    func lookAlikes(text: String) {
        #expect(ModelInputSanitizer.sanitized(text) == text)
    }

    @Test("A prefix is checked against the longer text, and only the prefix is returned")
    func prefixOfLongerText() {
        let token = "ghp" + "_" + Self.alnum36
        let lead = String(repeating: "a ", count: 50)
        let text = lead + token + " and the rest"
        #expect(
            ModelInputSanitizer.sanitizedPrefix(of: text, length: 110) == lead + "[redacted]")
        #expect(ModelInputSanitizer.sanitizedPrefix(of: text, length: 100) == lead)
        #expect(ModelInputSanitizer.sanitizedPrefix(of: "short 👨‍👩‍👧‍👦", length: 7) == "short 👨‍👩‍👧‍👦")
    }

    @Test(
        "An unquoted value after any key, token or password name is redacted, letters only or not",
        arguments: [
            "password=", "password: ", "passwords: ", "token: ", "tokens=", "secret: ", "secrets=",
            "api_key=", "apiKeys: ", "key: ", "keys=", "encryption_key=", "signing_key: ",
            "master-key=", "cache_keys=", "token:\n"
        ])
    func unquotedAssignments(name: String) {
        for value in ["correcthorsebattery", "correct-horse-1", "12345678"] {
            let out = ModelInputSanitizer.sanitized(name + value + " tail")
            #expect(out.hasSuffix("[redacted] tail") && !out.contains(value))
        }
    }

    @Test("Text glued to a secret with spaces in it is redacted with it, after a secret name")
    func gluedTails() {
        let key = "-----BEGIN " + "PRIVATE KEY-----\nfakebody\n-----END " + "PRIVATE KEY-----"
        for secret in ["Bearer fakefake12345678", key] {
            #expect(
                ModelInputSanitizer.sanitized("token=" + secret + "!tail") == "token=[redacted]")
        }
    }

    @Test("A long unterminated block is still redacted")
    func longUnterminatedBlock() {
        let body = String(repeating: "fake\n", count: 40_000)
        #expect(
            ModelInputSanitizer.sanitized("-----BEGIN " + "PRIVATE KEY-----\n" + body)
                == ModelInputSanitizer.placeholder)
    }

    @Test(
        "Reading a quoted value costs the same however long its line is",
        arguments: [#""fake-token-1","#, #""fake-token-1 "#, "'fake-token-1 and "])
    func quotedScanIsBounded(value: String) {
        let units = Array((value + String(repeating: "{n:1}, ", count: 2_000)).utf16)
        var reads = 0
        _ = ModelInputSanitizer.quotedValue(
            after: NSRange(location: 0, length: 1), length: units.count
        ) { index in
            reads += 1
            return units[index]
        }
        #expect(reads <= value.utf16.count + ModelInputSanitizer.closingQuoteReach + 2)
    }
}
