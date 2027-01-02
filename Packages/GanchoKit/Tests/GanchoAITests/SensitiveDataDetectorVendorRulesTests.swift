import Foundation
import GanchoKit
import Testing

@testable import GanchoAI

/// Vendor secret detection rules (GitLab, Hugging Face, Discord webhooks, and
/// Slack workflow/trigger webhooks) plus catalog coverage for every category.
/// Synthetic prefixes and webhook hosts are split mid-literal so push
/// protection does not flag fixture shapes in source.
@Suite("SensitiveDataDetector — vendor rules & catalog guard")
struct SensitiveDataDetectorVendorRulesTests {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // file → GanchoAITests
        .deletingLastPathComponent()  // → Tests
        .deletingLastPathComponent()  // → GanchoKit
        .deletingLastPathComponent()  // → Packages
        .deletingLastPathComponent()  // → repo root

    private static let catalogPaths = [
        "Apps/GanchoMac/Localizable.xcstrings",
        "Apps/GanchoiOS/Localizable.xcstrings"
    ]

    let detector = SensitiveDataDetector()

    // MARK: - Positives

    static let vendorSecrets: [(String, SensitiveDataDetector.Category)] = [
        // GitLab personal access token (standalone, embedded, lowercase, trailing hyphen,
        // real token ending with "-example", and all remaining Vitrine prefixes).
        ("gl" + "pat-a1B2c3D4e5F6g7H8i9J0", .gitlabToken),
        ("export GITLAB_TOKEN=" + "gl" + "pat-a1B2c3D4e5F6g7H8i9J0", .gitlabToken),
        ("gl" + "pat-" + "abcdefghijklmnopqrst", .gitlabToken),
        ("gl" + "pat-" + String(repeating: "a", count: 19) + "-", .gitlabToken),
        ("gl" + "pat-a1B2c3D4e5F6g7H8i9J0-example", .gitlabToken),
        ("gl" + "dt-a1B2c3D4e5F6g7H8i9J0", .gitlabToken),
        ("gl" + "rt-a1B2c3D4e5F6g7H8i9J0", .gitlabToken),
        ("gl" + "cbt-a1B2c3D4e5F6g7H8i9J0", .gitlabToken),
        ("gl" + "ptt-a1B2c3D4e5F6g7H8i9J0", .gitlabToken),
        ("gl" + "ft-a1B2c3D4e5F6g7H8i9J0", .gitlabToken),
        ("gl" + "oas-a1B2c3D4e5F6g7H8i9J0", .gitlabToken),
        ("gl" + "soat-a1B2c3D4e5F6g7H8i9J0", .gitlabToken),
        ("gl" + "imt-a1B2c3D4e5F6g7H8i9J0", .gitlabToken),
        ("gl" + "agent-a1B2c3D4e5F6g7H8i9J0", .gitlabToken),
        ("gl" + "rtr-a1B2c3D4e5F6g7H8i9J0", .gitlabToken),
        ("gl" + "jsrt-a1B2c3D4e5F6g7H8i9J0", .gitlabToken),
        ("gl" + "wt-a1B2c3D4e5F6g7H8i9J0", .gitlabToken),
        ("gl" + "ffct-a1B2c3D4e5F6g7H8i9J0", .gitlabToken),
        ("gl" + "hcat-a1B2c3D4e5F6g7H8i9J0", .gitlabToken),
        // GitLab tokens starting with placeholder-like words followed by random credential chars.
        ("gl" + "pat-Example9xK2mP7qR4tV8wZ1aB3", .gitlabToken),
        ("gl" + "pat-your_a1b2c3d4e5f6g7h8i9j0", .gitlabToken),
        ("gl" + "pat-placeholder9xK2mP7qR4tV8wZ1", .gitlabToken),
        // GitLab tokens preceded by underscore or combining mark (ASCII lookaround boundary).
        ("TOKEN_" + "gl" + "pat-a1B2c3D4e5F6g7H8i9J0", .gitlabToken),
        ("e\u{0301}" + "gl" + "pat-a1B2c3D4e5F6g7H8i9J0", .gitlabToken),
        // GitLab 17+ routable token format.
        ("gl" + "pat-a1B2c3D4e5F6g7H8i9J0.01.9a8b7c6d", .gitlabToken),
        // Glued to a JSON escape or a percent escape.
        (#"{"body":"Your new token:\n"# + "gl" + #"pat-a1B2c3D4e5F6g7H8i9J0"}"#, .gitlabToken),
        ("oauth2%3A" + "gl" + "pat-a1B2c3D4e5F6g7H8i9J0%40gitlab.com", .gitlabToken),
        (
            #"{"body":"Token:\t"# + "hf" + #"_AbCdEfGhIjKlMnOpQrStUvWxYz01234567"}"#,
            .huggingFaceToken
        ),
        // Hugging Face tokens (34+ alphanumeric chars, letters-only, mixed, embedded).
        ("hf" + "_AbCdEfGhIjKlMnOpQrStUvWxYzAbCdEfGh", .huggingFaceToken),
        ("hf" + "_AbCdEfGhIjKlMnOpQrStUvWxYz01234567", .huggingFaceToken),
        ("export HF_TOKEN=" + "hf" + "_AbCdEfGhIjKlMnOpQrStUvWxYz01234567", .huggingFaceToken),
        ("hf" + "_" + String(repeating: "a", count: 34), .huggingFaceToken),
        ("hf" + "_example1234567890abcdefghijklmnopq", .huggingFaceToken),
        ("MY_" + "hf" + "_AbCdEfGhIjKlMnOpQrStUvWxYz01234567", .huggingFaceToken),
        ("hf" + "_AbCdEfGhIjKlMnOpQrStUvWxYz01234567_prod", .huggingFaceToken),
        ("hf" + "_AbCdEfGhIjKlMnOpQrStUvWxYz01234567\u{0301}", .huggingFaceToken),
        // Discord webhooks (standard, ptb + v10, canary + discordapp, mixed-case, bare, :443).
        (
            "https://discord." + "com/api/webhooks/123456789012345678/"
                + "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789",
            .discordWebhookURL
        ),
        (
            "https://discord." + "com:443/api/webhooks/123456789012345678/"
                + "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789",
            .discordWebhookURL
        ),
        (
            "https://ptb.discord." + "com/api/v10/webhooks/123456789012345678/"
                + "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789",
            .discordWebhookURL
        ),
        (
            "https://canary.discordapp." + "com/api/webhooks/123456789012345678/"
                + String(repeating: "a", count: 34) + String(repeating: "B", count: 34),
            .discordWebhookURL
        ),
        (
            "https://Discord." + "com/api/Webhooks/123456789012345678/"
                + "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789",
            .discordWebhookURL
        ),
        (
            "discord." + "com/api/webhooks/123456789012345678/"
                + "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789",
            .discordWebhookURL
        ),
        (
            #"{"url":"https:\/\/discord."# + #"com\/api\/webhooks\/123456789012345678\/"#
                + #"AbCdEfGhIjKlMnOpQrStUvWxYz0123456789"}"#,
            .discordWebhookURL
        ),
        (
            #"{"msg":"Webhook:\ndiscord."# + "com/api/webhooks/123456789012345678/"
                + #"AbCdEfGhIjKlMnOpQrStUvWxYz0123456789"}"#,
            .discordWebhookURL
        ),
        // Slack webhooks glued to an escape or written with JSON-escaped slashes.
        (
            #"{"msg":"Webhook:\nhooks.slack."#
                + #"com/services/T12345678/B12345678/XXXXXXXXXXXXXXXXXXXXXXXX"}"#,
            .slackWebhookURL
        ),
        (
            "https%3A%2F%2Fhooks.slack."
                + "com/services/T12345678/B12345678/XXXXXXXXXXXXXXXXXXXXXXXX",
            .slackWebhookURL
        ),
        (
            #"{"url":"https:\/\/hooks.slack."#
                + #"com\/services\/T12345678\/B12345678\/XXXXXXXXXXXXXXXXXXXXXXXX"}"#,
            .slackWebhookURL
        ),
        // Slack workflow and trigger webhooks (plus mixed-case host).
        (
            "https://hooks.slack."
                + "com/triggers/T12345678/1234567890123/0123456789abcdef0123456789abcdef",
            .slackWebhookURL
        ),
        (
            "https://hooks.slack."
                + "com/workflows/T12345678/A12345678/123456789012345678/"
                + "0123456789abcdef0123456789abcdef",
            .slackWebhookURL
        ),
        (
            "https://Hooks.Slack."
                + "com/triggers/T12345678/1234567890123/0123456789abcdef0123456789abcdef",
            .slackWebhookURL
        ),
        (
            "https://hooks.slack."
                + "com:443/services/T12345678/B12345678/XXXXXXXXXXXXXXXXXXXXXXXX",
            .slackWebhookURL
        ),
        (
            "https://hooks.slack."
                + "com:443/workflows/T12345678/A12345678/123456789012345678/"
                + "0123456789abcdef0123456789abcdef",
            .slackWebhookURL
        ),
        (
            "https://hooks.slack."
                + "com:443/triggers/T12345678/1234567890123/0123456789abcdef0123456789abcdef",
            .slackWebhookURL
        )
    ]

    @Test("Detects vendor tokens and webhooks", arguments: vendorSecrets)
    func detectsVendorSecret(input: String, expected: SensitiveDataDetector.Category) {
        #expect(detector.detect(input) == expected, "Expected \(expected) for \(input)")
        #expect(detector.shouldConceal(input))
    }

    @Test("Routable GitLab tokens capture full suffix without swallowing trailing sentence period")
    func gitlabRoutableTokenFragmentBoundaries() throws {
        let base = "gl" + "pat-a1B2c3D4e5F6g7H8i9J0"
        let routable = "\(base).01.9a8b7c6d"
        let routableFinding = try #require(detector.detectFinding("See \(routable)."))
        #expect(routableFinding.category == .gitlabToken)
        #expect(routableFinding.matchedFragment == routable)

        let plainFinding = try #require(detector.detectFinding("See \(base)."))
        #expect(plainFinding.category == .gitlabToken)
        #expect(plainFinding.matchedFragment == base)
    }

    // MARK: - Negatives

    static let vendorNegatives: [String] = [
        "gl" + "pat-short",
        "gl" + "pat-your-gitlab-token-here",
        "gl" + "pat-your-gitlab-token-here.txt",
        "gl" + "pat-your_gitlab_token_placeholder_here",
        "gl" + "pat-your_gitlab_token_placeholder_here.01",
        "gl" + "pat-example_token_replace_me",
        "gl" + "pat-example_token_replace_me.bak",
        "gl" + "pat-placeholder000000000000",
        "gl" + "pat-placeholder000000000000.env",
        "gl" + "pat-changeme_placeholder_here",
        "gl" + "pat-redacted_token_here_0000",
        "gl" + "pat-YOUR_GITLAB_TOKEN_HERE",
        "gl" + "agent-kubernetes-deployment-prod",
        "kubectl get pods -n " + "gl" + "agent-production-cluster-v2",
        "gl" + "rt-runner-configuration-manager.yaml",
        "gl" + "agent-k8s-production-cluster",
        "gl" + "dt-production-v1beta1-config",
        "kubectl logs " + "gl" + "rt-runner-7d9f8b6c5d-x2k4p",
        "hf" + "_hub_download(repo_id='org/model')",
        "hf" + "_short",
        "hf" + "_exampleplaceholder" + String(repeating: "0", count: 16),
        "hf" + "_placeholder" + String(repeating: "0", count: 23),
        "hf" + "_yourtokenhere" + String(repeating: "0", count: 21),
        "https://discord." + "com/developers/docs/resources/webhook",
        "https://evil-discord." + "com/api/webhooks/123456789012345678/"
            + "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789",
        "https://evil-discord." + "com:443/api/webhooks/123456789012345678/"
            + "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789",
        "https://sub.discord." + "com/api/webhooks/123456789012345678/"
            + "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789",
        "https://hooks.slack." + "com/docs/configuring-incoming-webhooks",
        "https://hooks.slack." + "com/services/about",
        "https://evil-hooks.slack." + "com/services/T12345678/B12345678/XXXXXXXXXXXXXXXXXXXXXXXX",
        "https://evil-hooks.slack."
            + "com:443/services/T12345678/B12345678/XXXXXXXXXXXXXXXXXXXXXXXX",
        "https://hooks.slack."
            + "com/workflows/T12345678/A12345678/123456789012345678/short"
    ]

    @Test(
        "Rejects placeholders, docs, spoofed hosts, and short segments", arguments: vendorNegatives)
    func rejectsVendorNegatives(input: String) {
        #expect(detector.detect(input) == nil, "Expected nil for \(input)")
        #expect(!detector.shouldConceal(input), "Expected clean conceal for \(input)")
    }

    // MARK: - Invisible scalars

    static let splitSecrets: [(String, String, SensitiveDataDetector.Category)] = [
        ("gl" + "pat-a1B2c3D4", "e5F6g7H8i9J0", .gitlabToken),
        ("hf" + "_AbCdEfGhIjKl", "MnOpQrStUvWxYz01234567", .huggingFaceToken),
        (
            "discord." + "com/api/webhooks/1234567890",
            "12345678/AbCdEfGhIjKlMnOpQrStUvWxYz0123456789", .discordWebhookURL
        ),
        (
            "hooks.slack." + "com/services/T1234",
            "5678/B12345678/XXXXXXXXXXXXXXXXXXXXXXXX", .slackWebhookURL
        ),
        (
            "hooks.slack." + "com/workflows/T1234",
            "5678/A12345678/123456789012345678/0123456789abcdef0123456789abcdef",
            .slackWebhookURL
        )
    ]

    @Test("Finds a secret split by or glued to an invisible scalar", arguments: splitSecrets)
    func splitVendorSecret(
        head: String, tail: String, expected: SensitiveDataDetector.Category
    ) {
        let gap = "\u{200B}"
        for text in [
            "use \(head)\(gap)\(tail) now", "key\(gap)\(head)\(tail) now",
            "use \(head)\(tail)\(gap)Copy", "key\(gap)\(head)\(gap)\(tail) now",
            #"body:\n"# + "\(head)\(gap)\(tail) now"
        ] {
            #expect(detector.detect(text) == expected, "\(text)")
        }
    }

    @Test("An invisible scalar elsewhere does not relax the rules", arguments: vendorNegatives)
    func negativesNextToInvisibleScalar(input: String) {
        #expect(detector.detect("\(input) \u{200B}ok") == nil, "\(input)")
    }

    // MARK: - Policy & fragment exceptions

    @Test("Disabled groups skip detection while shouldConceal still protects")
    func disabledGroupPolicyForVendorRules() {
        let gitlab = "export GITLAB_TOKEN=" + "gl" + "pat-a1B2c3D4e5F6g7H8i9J0"
        let hf = "export HF_TOKEN=" + "hf" + "_AbCdEfGhIjKlMnOpQrStUvWxYz01234567"
        let discord =
            "https://discord." + "com/api/webhooks/123456789012345678/"
            + "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789"
        let slackWorkflow =
            "https://hooks.slack."
            + "com/workflows/T12345678/A12345678/123456789012345678/"
            + "0123456789abcdef0123456789abcdef"

        let noOtherKeys = SecretDetectionPolicy(disabledGroups: [.otherAPIKeys])
        for sample in [gitlab, hf, discord] {
            #expect(detector.detect(sample, policy: noOtherKeys) == nil)
            #expect(detector.shouldConceal(sample, policy: noOtherKeys))
        }

        let noSlack = SecretDetectionPolicy(disabledGroups: [.slackTokens])
        #expect(detector.detect(slackWorkflow, policy: noSlack) == nil)
        #expect(detector.shouldConceal(slackWorkflow, policy: noSlack))
    }

    @Test("Fragment exceptions scope per token and stay scheme-invariant for Discord")
    func fragmentExceptionsAreScopedAndSchemeInvariant() throws {
        let firstGitLab = "gl" + "pat-a1B2c3D4e5F6g7H8i9J0"
        let secondGitLab = "gl" + "pat-z9Y8x7W6v5U4t3S2r1Q0"
        let pair = "\(firstGitLab)\n\(secondGitLab)"
        let gitlabFinding = try #require(detector.detectFinding(firstGitLab))

        var gitlabPolicy = SecretDetectionPolicy(exceptionKey: .testKey)
        gitlabPolicy.allow(fullText: "other", matchedFragments: [gitlabFinding.matchedFragment])
        #expect(detector.detect(firstGitLab, policy: gitlabPolicy) == nil)
        #expect(detector.detect(pair, policy: gitlabPolicy) == .gitlabToken)

        let httpsDiscord =
            "https://discord." + "com/api/webhooks/123456789012345678/"
            + "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789"
        let bareDiscord =
            "discord." + "com/api/webhooks/123456789012345678/"
            + "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789"
        let secondDiscord =
            "https://discord." + "com/api/webhooks/987654321098765432/"
            + "ZyXwVuTsRqPoNmLkJiHgFeDcBa9876543210"
        let discordFinding = try #require(detector.detectFinding(httpsDiscord))

        var discordPolicy = SecretDetectionPolicy(exceptionKey: .testKey)
        discordPolicy.allow(fullText: "other", matchedFragments: [discordFinding.matchedFragment])
        #expect(detector.detect(bareDiscord, policy: discordPolicy) == nil)
        #expect(
            detector.detect("\(httpsDiscord)\n\(secondDiscord)", policy: discordPolicy)
                == .discordWebhookURL)
    }

    // MARK: - Long values

    @Test("A token too long for an ICU counted loop is still detected")
    func longTokensAreDetected() {
        let body = String(repeating: "a1B2", count: 250_000)
        let webhook = "com/api/webhooks/123456789012345678/"
        #expect(detector.detect("gl" + "pat-" + body) == .gitlabToken)
        let dotted = "gl" + "pat-a1B2c3D4e5F6g7H8i9J0" + String(repeating: ".a", count: 1_000_000)
        #expect(detector.detect(dotted) == .gitlabToken)
        #expect(detector.detect("hf" + "_" + body) == .huggingFaceToken)
        #expect(detector.detect("discord." + webhook + body) == .discordWebhookURL)
    }

    // MARK: - Localization catalog guard

    /// Titles reach SwiftUI as runtime keys, so nothing else notices a missing entry.
    /// `LocalizationTests` already requires Spanish for every key that exists.
    @Test("Every Category.title is a key in the Mac and iOS catalogs")
    func everyCategoryTitleIsLocalized() throws {
        for path in Self.catalogPaths {
            let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent(path))
            let catalog = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let strings = try #require(catalog?["strings"] as? [String: Any])
            for category in SensitiveDataDetector.Category.allCases {
                #expect(strings[category.title] != nil, "'\(category.title)' missing in \(path)")
            }
        }
    }
}
