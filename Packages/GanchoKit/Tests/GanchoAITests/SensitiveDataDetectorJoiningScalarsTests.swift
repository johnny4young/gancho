import Foundation
import GanchoKit
import Testing

@testable import GanchoAI

@Suite("SensitiveDataDetector — joining and zero-width scalar bypasses")
struct SensitiveDataDetectorJoiningScalarsTests {
    let detector = SensitiveDataDetector()

    private static let scalars: [Unicode.Scalar] = [
        "\u{00AD}", "\u{0301}", "\u{034F}", "\u{0600}", "\u{061C}", "\u{180E}",
        "\u{200B}", "\u{200C}", "\u{200D}", "\u{202E}", "\u{2060}", "\u{2800}",
        "\u{FE0F}", "\u{FEFF}", "\u{3164}", "\u{20E3}"
    ]

    private func policyWithKey() throws -> SecretDetectionPolicy {
        let key = try #require(SecretExceptionKey.random())
        return SecretDetectionPolicy(exceptionKey: key)
    }

    @Test("Detects sentence-embedded secrets across all target invisible scalars")
    func scalarMatrix() {
        for scalar in Self.scalars {
            let s = String(scalar)
            let cases: [(String, SensitiveDataDetector.Category)] = [
                ("env AKIA\(s)IOSFODNN7EXAMPLE here", .awsAccessKey),
                ("key sk_live_\(s)4eC39HqLyjWDarjtT1zdp7dc!", .stripeSecretKey),
                ("tok ghp_\(s)abcdefghijklmnopqrstuvwxyz0123456789.", .githubToken),
                ("ai sk-proj-abc123DEF456\(s)ghi789JKL012mno345PQR678", .openAIKey),
                ("card 4111\(s) 1111 1111 1111 exp", .creditCard),
                ("pass\(s)word: Sup3r$ecret!", .probablePassword),
                ("contrase\u{006E}\u{0303}a: MiClave#2026\(s)", .probablePassword),
                ("db postgres://admin:Sup3r\(s)Pass@db.local/app", .probablePassword)
            ]
            for (text, expected) in cases {
                #expect(
                    detector.detect(text) == expected,
                    "scalar U+\(String(scalar.value, radix: 16)) bypassed \(expected): \(text)")
            }

            let jwt =
                "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9"
                + ".\(s)eyJzdWIiOiIxMjMifQ.c2lnbmF0dXJl"
            #expect(
                detector.shouldConceal(jwt),
                "scalar U+\(String(scalar.value, radix: 16)) bypassed JWT concealment")
        }
    }

    @Test("Bare obfuscated Stripe key matches structured rule instead of probablePassword")
    func structuredRulePrecedenceOverPasswordHeuristic() {
        let obfuscated = "sk_live_4eC39HqLyjWDarjt\u{200B}T1zdp7dc"
        #expect(detector.detect(obfuscated) == .stripeSecretKey)
    }

    @Test("Detects single-token high-entropy password with inline ZWSP")
    func singleTokenEntropyWithZWSP() {
        #expect(detector.detect("a3b4c5d6\u{200B}e7f8g9h0i1j2k3l4m5n6") == .probablePassword)
    }

    @Test("Exceptions for a clean secret and for its split copy never cover each other")
    func exceptionIsolation() throws {
        let clean = "AKIAIOSFODNN7EXAMPLE"
        let split = "AKIA\u{200B}IOSFODNN7EXAMPLE"

        var allowClean = try policyWithKey()
        allowClean.allow(fullText: "other", matchedFragments: [clean])
        #expect(detector.detect(clean, policy: allowClean) == nil)
        #expect(detector.detect(split, policy: allowClean) == .awsAccessKey)
        for text in ["\(clean)\u{200D}", "\(clean)\u{0301}", " \u{3164}\(clean)"] {
            #expect(detector.detect(text) == .awsAccessKey, "\(text)")
            #expect(detector.detect(text, policy: allowClean) == nil, "\(text)")
        }

        var allowSplit = try policyWithKey()
        allowSplit.allow(
            fullText: split, matchedFragments: detector.allFindings(split).map(\.matchedFragment))
        #expect(detector.detect("edited \(split)", policy: allowSplit) == nil)
        #expect(detector.detect(clean, policy: allowSplit) == .awsAccessKey)

        let cleanCard = "4111111111111111"
        var allowCard = try policyWithKey()
        allowCard.allow(fullText: "other", matchedFragments: [cleanCard])
        #expect(detector.detect("4111 1111 1111 1111\u{200B}", policy: allowCard) == nil)
        #expect(detector.detect("4111\u{200B}111111111111", policy: allowCard) == .creditCard)

        let passwordFragment = "PASS" + "WORD=Sup3r$" + "ecret!"
        var allowPassword = try policyWithKey()
        allowPassword.allow(fullText: "other", matchedFragments: [passwordFragment])
        #expect(detector.detect("⚠️\(passwordFragment)", policy: allowPassword) == nil)
    }

    @Test(
        "Finds a secret an invisible scalar separates from the next word",
        arguments: [
            "Access key AKIAIOSFODNN7EXAMPLE\u{200B}Copy and save it",
            "Access key\u{200B}AKIAIOSFODNN7EXAMPLE saved",
            "Access key 1\u{FE0F}\u{20E3}AKIAIOSFODNN7EXAMPLE saved",
            "Access key\u{200B}\u{20E3}AKIAIOSFODNN7EXAMPLE saved",
            "Access key\u{200B}AKIA\u{200B}IOSFODNN7EXAMPLE saved",
            "Access key AKIA\u{200B}IOSFODNN7EXAMPLE\u{200B}Copy and save it"
        ])
    func secretGluedToAWord(text: String) {
        #expect(detector.detect(text) == .awsAccessKey)
    }

    @Test("Glued text without a dropped scalar at the edge stays clean")
    func gluedWithoutGap() {
        #expect(detector.detect("xAKIAIOSFODNN7EXAMPLE caf\u{65}\u{0301}") == nil)
        #expect(detector.detect("AKIAIOSFODNN7EXAMPLEx \u{200B}") == nil)
    }

    @Test(
        "A decomposed accented word is not a random password",
        arguments: ["InformeTécnicoWebGLyDockerK8s", "PresupuestoJardínZonaNorte2026vF"])
    func decomposedWords(word: String) {
        #expect(detector.detect(word.precomposedStringWithCanonicalMapping) == nil)
        #expect(detector.detect(word.decomposedStringWithCanonicalMapping) == nil)
    }

    @Test("A raw match next to a stripped scalar is reported once")
    func nonDuplicationInAllFindings() {
        let singleCases = [
            "\u{FEFF}AKIAIOSFODNN7EXAMPLE",
            "a \u{200B}AKIAIOSFODNN7EXAMPLE",
            "⚠️" + "PASS" + "WORD=Sup3r$" + "ecret!",
            "cafe\u{0301}4111111111111111",
            "4111 1111 1111 1111\u{200B}",
            "note\u{200B} here and AKIAIOSFODNN7EXAMPLE"
        ]
        for text in singleCases {
            #expect(detector.allFindings(text).count == 1, "expected 1 finding for: \(text)")
        }
    }

    @Test("Keeps obfuscated PWD non-path assignment and benign Unicode prose clean")
    func negativesStayClean() {
        let benign = [
            "run P\u{200B}WD=correcthorsebattery now",
            "La reunión se movió para el jueves",
            "cafe\u{0301}",
            "👨‍👩‍👧‍👦",
            "👍🏽",
            "❤️",
            "1⃣.2⃣",
            "\u{200B}\u{200D}\u{FEFF}",
            "contrase\u{006E}\u{0303}a: contrasena"
        ]
        for text in benign {
            #expect(detector.detect(text) == nil, "false positive for: \(text)")
        }
    }

    @Test("Edge ZWSP never creates false-positive password matches")
    func edgeZWSPSingleTokenEligibility() {
        let publishable = "pk_" + "live_AbCdEf123456"
        let benignWithZWSP = [
            "Ab123456789\u{200B}",
            "\u{200B}\(publishable)",
            "/Users/me/App12\u{200B}"
        ]
        for text in benignWithZWSP {
            #expect(detector.detect(text) == nil, "false positive for: \(text)")
        }
    }

    @Test(
        "Finds a card that is both split and next to other digits",
        arguments: [
            "Card 4111\u{200B} 1111 1111 1111\u{200B}12/27",
            "Ref 2026\u{200B}4111 1111\u{200B} 1111 1111 ok",
            "Card 4111\u{200B}1111 1111 1111\u{200B}_note"
        ])
    func splitCardNextToDigits(text: String) {
        #expect(detector.detect(text) == .creditCard)
    }

    @Test(
        "Finds the whole card after other digits",
        arguments: [
            ("Ref A1 41111111 11111111 ok", "4111111111111111"),
            ("Card 1 41111111-11111111 ok", "4111111111111111"),
            ("Ref A-1 41111111 11111111 ok", "4111111111111111"),
            ("Ref A1 2 41111111 11111111 ok", "4111111111111111"),
            ("Ref A1 30 4111 1111 1111 1111 ok", "4111111111111111"),
            ("Ref A1 38 5555 5555 5555 4444 ok", "5555555555554444"),
            ("Ref A1 57 4012 8888 8888 1881 ok", "4012888888881881")
        ])
    func cardAfterDigits(text: String, card: String) {
        let finding = detector.detectFinding(text)
        #expect(finding?.category == .creditCard)
        #expect(finding?.matchedFragment == card)
    }

    @Test("A card after a keycap is found; a UUID and a date range are not cards")
    func cardLookalikes() {
        #expect(
            detector.detect("Card 1\u{FE0F}\u{20E3}4111\u{200B} 1111 1111 1111") == .creditCard)
        #expect(detector.detect("id 550e8400-e29b-4a12-8123-446655440006 ok") == nil)
        #expect(detector.detect("from 1 20260101 20261231 ok") == nil)
    }

    @Test(
        "A pair inside a list of 8-digit numbers is not a card",
        arguments: [
            "10000001 41111111 11111111 10000002",
            "10000001 10000003 41111111 11111111",
            "1 41111111 11111111 10000002"
        ])
    func eightDigitList(text: String) {
        #expect(detector.detect(text) == nil)
        #expect(ModelInputSanitizer.sanitized(text) == text)
    }

    @Test("A run of keycap emoji is not a card")
    func keycapRun() {
        let keycaps = "12345678910111213".map { "\($0)\u{FE0F}\u{20E3}" }.joined()
        #expect(detector.detect(keycaps) == nil)
        #expect(ModelInputSanitizer.sanitized(keycaps) == keycaps)
    }

    @Test(
        "A word ending before sk- is not a key",
        arguments: [
            "Trasa Gdańsk-Wrzeszcz-Politechnika o 9:00",
            "Trasa Gdan\u{0301}sk-Wrzeszcz-Politechnika o 9:00",
            "Trasa Gdań\u{00AD}sk-Wrzeszcz-Politechnika o 9:00"
        ])
    func wordsEndingInAPrefix(text: String) {
        #expect(detector.detect(text) == nil)
    }

    @Test("An exception for a clean key holds next to an invisible scalar")
    func cleanKeyGluedToAWord() throws {
        var policy = try policyWithKey()
        policy.allow(fullText: "other", matchedFragments: ["AKIAIOSFODNN7EXAMPLE"])
        #expect(detector.detect("key AKIAIOSFODNN7EXAMPLE\u{200B}Copy", policy: policy) == nil)
    }
}
