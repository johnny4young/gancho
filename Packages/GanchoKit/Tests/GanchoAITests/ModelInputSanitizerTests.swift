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
    }

    @Test("Every structured secret family detected by SensitiveDataDetector is redacted")
    func parityWithSensitiveDataDetector() {
        let alnum36 = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        let samples: [(label: String, secret: String)] = [
            ("Stripe live", "sk_" + "live_51AbCdEfGhIjKlMnOpQrStUv"),
            ("Stripe restricted", "rk_" + "test_99ZxYwVuTsRqPoNmLkJiHg"),
            ("GitHub OAuth", "gh" + "o_" + alnum36),
            ("GitHub user", "gh" + "u_" + alnum36),
            ("GitHub server", "gh" + "s_" + alnum36),
            ("GitHub refresh", "gh" + "r_" + alnum36),
            ("AWS STS", "AS" + "IAIOSFODNN7EXAMPLE"),
            ("Google API", "AI" + "zaSyDaGmWKa4JsXZ-HjGw7ISLn_3namBGewQe"),
            ("npm token", "np" + "m_" + alnum36),
            (
                "Slack webhook",
                "https://hooks.slack.com/" + "services/T00000000/B00000000/XXXXXXXXXXXXXXXXXXXXXXXX"
            ),
            (
                "Azure connection key",
                "AccountKey=" + "dGVzdGtleWZvcmF6dXJlc3RvcmFnZWNvbm5lY3Rpb25zdHJpbmc="
            )
        ]
        for sample in samples {
            let input = "memo before \(sample.secret) memo after"
            let output = ModelInputSanitizer.sanitized(input)
            #expect(!output.contains(sample.secret), "leaked \(sample.label): \(output)")
            #expect(
                output.contains(ModelInputSanitizer.placeholder),
                "missing placeholder for \(sample.label)")
            #expect(output.contains("memo before") && output.contains("memo after"))
        }

        let pgp = """
            note
            -----BEGIN PGP PRIVATE KEY BLOCK-----
            lQOYBGX...secretbody...
            -----END PGP PRIVATE KEY BLOCK-----
            end
            """
        let sanitizedPGP = ModelInputSanitizer.sanitized(pgp)
        #expect(!sanitizedPGP.contains("secretbody"))
        #expect(sanitizedPGP.contains("note") && sanitizedPGP.contains("end"))
    }
}
