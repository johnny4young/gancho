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

    @Test("Maps matches accurately next to ZWJ emoji and surrogate pairs")
    func emojiAdjacent() {
        let text = "👨‍👩‍👧‍👦 AKIA\u{200B}IOSFODNN7EXAMPLE 😀"
        let finding = detector.detectFinding(text)
        #expect(finding?.category == .awsAccessKey)
        #expect(finding?.matchedFragment == "AKIA\u{200B}IOSFODNN7EXAMPLE")
    }

    @Test("Allowlist stays isolated between clean, inline-obfuscated, and trailing-scalar secrets")
    func exceptionIsolation() throws {
        let cleanKey = "AKIAIOSFODNN7EXAMPLE"
        let inlineKey = "AKIA\u{200B}IOSFODNN7EXAMPLE"
        let trailingZWJ = "AKIAIOSFODNN7EXAMPLE\u{200D}"
        let trailingZWSP = "AKIAIOSFODNN7EXAMPLE\u{200B}"
        let trailingAcute = "AKIAIOSFODNN7EXAMPLE\u{0301}"
        let leadingHangul = " \u{3164}AKIAIOSFODNN7EXAMPLE"

        var allowClean = try policyWithKey()
        allowClean.allow(fullText: "other", matchedFragments: [cleanKey])
        #expect(detector.detect(cleanKey, policy: allowClean) == nil)
        #expect(detector.detect(inlineKey, policy: allowClean) == .awsAccessKey)
        #expect(detector.detect(trailingZWJ, policy: allowClean) == .awsAccessKey)
        #expect(detector.detect(trailingZWSP, policy: allowClean) == .awsAccessKey)
        #expect(detector.detect(trailingAcute, policy: allowClean) == .awsAccessKey)
        #expect(detector.detect(leadingHangul, policy: allowClean) == .awsAccessKey)

        var allowObfuscated = try policyWithKey()
        allowObfuscated.allow(fullText: "other", matchedFragments: [inlineKey])
        #expect(detector.detect(inlineKey, policy: allowObfuscated) == nil)
        #expect(detector.detect(cleanKey, policy: allowObfuscated) == .awsAccessKey)

        let cleanCard = "4111111111111111"
        let obfuscatedCard = "4111\u{200B}111111111111"
        var allowCard = try policyWithKey()
        allowCard.allow(fullText: "other", matchedFragments: [cleanCard])
        #expect(detector.detect("4111 1111 1111 1111\u{200B}", policy: allowCard) == nil)
        #expect(detector.detect(obfuscatedCard, policy: allowCard) == .creditCard)

        let passwordFragment = "PASS" + "WORD=Sup3r$" + "ecret!"
        var allowPassword = try policyWithKey()
        allowPassword.allow(fullText: "other", matchedFragments: [passwordFragment])
        #expect(detector.detect("⚠️\(passwordFragment)", policy: allowPassword) == nil)
    }

    @Test(
        "Leading Hangul fillers stay inside matchedFragment while preceding combining marks do not")
    func leadingFillersIsolatedAndCombiningMarksPreserved() {
        let stripe = "sk_" + "live_4eC39HqLyjWDarjtT1zdp7dc"
        let github = "ghp_" + "abcdefghijklmnopqrstuvwxyz0123456789"
        let openAI = "sk-" + "proj-abc123DEF456ghi789JKL012"
        let leadingCases: [(String, String)] = [
            (" \u{3164}AKIAIOSFODNN7EXAMPLE", "\u{3164}AKIAIOSFODNN7EXAMPLE"),
            (" \u{115F}\(stripe)", "\u{115F}\(stripe)"),
            (":\u{FFA0}\(github)", "\u{FFA0}\(github)"),
            (" \u{1160}\(openAI)", "\u{1160}\(openAI)")
        ]
        for (input, expected) in leadingCases {
            #expect(detector.detectFinding(input)?.matchedFragment == expected, "for: \(input)")
        }

        let cardWithPrecedingMark = "cafe\u{0301}4111\u{200B}111111111111"
        #expect(
            detector.detectFinding(cardWithPrecedingMark)?.matchedFragment
                == "4111\u{200B}111111111111")
    }

    @Test("Deduplication scales linearly on 4,000 raw keys alongside a trailing ZWSP")
    func linearTimeDeduplicationOnRepeatedKeys() {
        let text = String(repeating: "AKIAIOSFODNN7EXAMPLE ", count: 4_000) + "\u{200B}"
        let start = ContinuousClock.now
        let findings = detector.allFindings(text)
        let elapsed = ContinuousClock.now - start
        #expect(findings.count == 4_000)
        #expect(elapsed < .seconds(1), "dedup took \(elapsed)")
    }

    @Test("Outer range containment handles nested and overlapping raw ranges")
    func outerRangeContainment() {
        let s = "0123456789"
        func r(_ start: Int, _ end: Int) -> Range<String.Index> {
            s.index(s.startIndex, offsetBy: start)..<s.index(s.startIndex, offsetBy: end)
        }
        let outer = SensitiveDataDetector.outerSortedRanges([r(2, 5), r(0, 8), r(6, 9)])
        #expect(outer == [r(0, 8), r(6, 9)])
        #expect(SensitiveDataDetector.isCovered(r(2, 5), by: outer))
        #expect(SensitiveDataDetector.isCovered(r(6, 9), by: outer))
        #expect(!SensitiveDataDetector.isCovered(r(5, 9), by: outer))
        #expect(!SensitiveDataDetector.isCovered(r(0, 9), by: outer))
        #expect(!SensitiveDataDetector.isCovered(r(0, 1), by: []))
    }

    @Test(
        "Does not duplicate raw matches adjacent to stripped scalars while preserving distinct repeats"
    )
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

        let repeated = "AKIAIOSFODNN7EXAMPLE and AKIAIOSFODNN7EXAMPLE\u{200B}!"
        #expect(detector.allFindings(repeated).count == 2)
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

    @Test("Edge ZWSP never creates false-positive password matches and stays isolated on real ones")
    func edgeZWSPSingleTokenEligibility() throws {
        let publishable = "pk_" + "live_AbCdEf123456"
        let benignWithZWSP = [
            "Ab123456789\u{200B}",
            "\u{200B}\(publishable)",
            "/Users/me/App12\u{200B}"
        ]
        for text in benignWithZWSP {
            #expect(detector.detect(text) == nil, "false positive for: \(text)")
        }

        let real = "Ab12!@cd34EF"
        let realWithZWSP = "\(real)\u{200B}"
        var allowClean = try policyWithKey()
        allowClean.allow(fullText: "other", matchedFragments: [real])
        #expect(
            detector.detectFinding(realWithZWSP, policy: allowClean)?.matchedFragment
                == realWithZWSP)
    }
}
