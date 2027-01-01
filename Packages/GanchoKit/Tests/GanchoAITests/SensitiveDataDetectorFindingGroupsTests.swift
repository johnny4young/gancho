import Foundation
import GanchoKit
import Testing

@testable import GanchoAI

@Suite("SensitiveDataDetector — finding groups and exact spans")
struct SensitiveDataDetectorFindingGroupsTests {
    private let awsKey = "AKIA" + "IOSFODNN7EXAMPLE"
    private let awsKey2 = "AKIA" + "I44QH8DHBEXAMPLE"
    private let bearerTok = "abc123def456" + "ghi789jkl012"
    private let githubTok = "ghp_" + String(repeating: "A1b2", count: 9)

    @Test("AWS key and Authorization header form two groups; auth group carries both fragments")
    func awsAndAuthHeader() {
        let detector = SensitiveDataDetector()
        let text = "key=\(awsKey)\nAuthorization: Bearer \(bearerTok)"
        let groups = detector.findingGroups(text)
        #expect(groups.count == 2)

        #expect(groups[0].primaryCategory == .awsAccessKey)
        #expect(groups[0].lines == [1])
        #expect(groups[0].allowsFragmentException)
        #expect(groups[0].fragments == [awsKey])

        #expect(groups[1].primaryCategory == .authorizationHeader)
        #expect(groups[1].lines == [2])
        #expect(groups[1].allowsFragmentException)
        #expect(groups[1].fragments.contains("Authorization: Bearer \(bearerTok)"))
        #expect(groups[1].fragments.contains("Bearer \(bearerTok)"))
    }

    @Test("Authorization header on line 1 merges transitively with bare Bearer on line 3")
    func transitiveBearerMerge() {
        let detector = SensitiveDataDetector()
        let text = "Authorization: Bearer \(bearerTok)\nplain\nBearer \(bearerTok)"
        let groups = detector.findingGroups(text)
        #expect(groups.count == 1)
        #expect(groups[0].primaryCategory == .authorizationHeader)
        #expect(groups[0].lines == [1, 3])
        #expect(groups[0].spanOffsets.count == 3)
        #expect(groups[0].fragments.contains("Authorization: Bearer \(bearerTok)"))
        #expect(groups[0].fragments.contains("Bearer \(bearerTok)"))
    }

    @Test("Authorization Bearer GitHub token merges with bare GitHub token on another line")
    func transitiveGitHubTokenMerge() {
        let detector = SensitiveDataDetector()
        let text = "Authorization: Bearer \(githubTok)\nfoo\nbar\n\(githubTok)"
        let groups = detector.findingGroups(text)
        #expect(groups.count == 1)
        #expect(groups[0].primaryCategory == .githubToken)
        #expect(groups[0].categories.contains(.githubToken))
        #expect(groups[0].categories.contains(.authorizationHeader))
        #expect(groups[0].lines == [1, 4])
    }

    @Test("Two distinct AWS keys on the same line produce distinct groups and span offsets")
    func twoKeysSameLine() {
        let detector = SensitiveDataDetector()
        let text = "a=\(awsKey) b=\(awsKey2)"
        let groups = detector.findingGroups(text)
        #expect(groups.count == 2)
        #expect(groups[0].lines == [1])
        #expect(groups[1].lines == [1])
        #expect(groups[0].spanOffsets != groups[1].spanOffsets)
        #expect(groups[0].fragments == [awsKey])
        #expect(groups[1].fragments == [awsKey2])
    }

    @Test("Formatted credit card reports exact formatted span and line number")
    func formattedCardSpanAndLine() {
        let detector = SensitiveDataDetector()
        let card = "4111" + " 1111 1111 1111"
        let text = "header\n\ncard: \(card) end"
        let groups = detector.findingGroups(text)
        #expect(groups.count == 1)
        #expect(groups[0].primaryCategory == .creditCard)
        #expect(groups[0].lines == [3])
        #expect(groups[0].fragments == ["4111111111111111"])
        let span = groups[0].spanOffsets[0]
        let lower = String.Index(utf16Offset: span.lowerBound, in: text)
        let upper = String.Index(utf16Offset: span.upperBound, in: text)
        #expect(String(text[lower..<upper]) == card)
    }

    @Test("Credential URL and standalone password emit exact sub-spans")
    func credentialURLAndStandalonePassword() {
        let detector = SensitiveDataDetector()
        let url = "postgres://admin:" + "s3cr3tPass@db.internal:5432/app"
        let text = "line1\r\nDSN=(\(url)),"
        let urlGroups = detector.findingGroups(text)
        #expect(urlGroups.count == 1)
        #expect(urlGroups[0].lines == [2])
        #expect(urlGroups[0].fragments == [url])
        let urlSpan = urlGroups[0].spanOffsets[0]
        let lower = String.Index(utf16Offset: urlSpan.lowerBound, in: text)
        let upper = String.Index(utf16Offset: urlSpan.upperBound, in: text)
        #expect(String(text[lower..<upper]) == url)

        let pw = "X9$mK2!qL7#v" + "R4@pZ8&w"
        let padded = "  \n\(pw)  "
        let pwGroups = detector.findingGroups(padded)
        #expect(pwGroups.count == 1)
        #expect(pwGroups[0].lines == [2])
        #expect(pwGroups[0].fragments == [pw])
        let pwSpan = pwGroups[0].spanOffsets[0]
        let pLower = String.Index(utf16Offset: pwSpan.lowerBound, in: padded)
        let pUpper = String.Index(utf16Offset: pwSpan.upperBound, in: padded)
        #expect(String(padded[pLower..<pUpper]) == pw)
    }

    @Test(
        "Vendor tokens group on their own, without the text around them",
        arguments: [
            "glpat-" + "Zx9Kq2Lm7Rt4Vw8Yb3Nc", "hf_" + "aB3dE6gH9jK2mN5pQ8sT1vW4yZ7bC0eF3h",
            "discord.com/api/webhooks/" + "1234567890123456/"
                + "aB3dE6gH9jK2mN5pQ8sT1vW4yZ7bC0eF3h"
        ])
    func vendorTokensGroupAlone(token: String) {
        let groups = SensitiveDataDetector().findingGroups("aws=\(awsKey)\nvalue: \(token) end")
        #expect(groups.map(\.fragments) == [[awsKey], [token]])
        #expect(groups.map(\.lines) == [[1], [2]])
    }

    @Test("Fixed-header findings disallow fragment exceptions")
    func fixedHeaderGroupDisallowsFragments() {
        let detector = SensitiveDataDetector()
        let header = "-----BEGIN PRIV" + "ATE KEY-----"
        let text = "\(header)\nMIIEvAIBADANBgkqhkiG9w0BAQEFAASC\nkey=\(awsKey)"
        let groups = detector.findingGroups(text)
        #expect(groups.count == 2)
        #expect(groups[0].primaryCategory == .pemPrivateKey)
        #expect(!groups[0].allowsFragmentException)
        #expect(groups[0].fragments.isEmpty)
        #expect(groups[1].primaryCategory == .awsAccessKey)
        #expect(groups[1].allowsFragmentException)
    }

    @Test(
        "Context password assignment does not deduplicate an identical credential URL on another line"
    )
    func contextPasswordAndIdenticalCredentialURLStayDistinct() {
        let detector = SensitiveDataDetector()
        let scheme = "https" + "://"
        let userPass = "user:" + "s3cr3t" + "p4ss"
        let url = "\(scheme)\(userPass)@db.example.com"
        let text = "password=\(url)\nendpoint=\(url)"
        let groups = detector.findingGroups(text)
        #expect(groups.count == 2)
        guard groups.count == 2 else { return }
        #expect(groups[0].lines == [1])
        #expect(groups[1].lines == [2])
        #expect(groups[0].fragments == ["password=\(url)"])
        #expect(groups[1].fragments == [url])

        let key = SecretExceptionKey(
            bytes: Data(repeating: 9, count: SecretExceptionKey.byteCount))
        var policy = SecretDetectionPolicy(exceptionKey: key)
        if let exception = policy.makeException(
            fullText: text,
            matchedFragments: groups[0].fragments,
            clipID: UUID(),
            allowsFullText: false)
        {
            policy.allow(exception)
        }
        #expect(detector.shouldConceal("endpoint=\(url)", policy: policy))
    }

    private func allowing(
        _ group: SensitiveDataDetector.FindingGroup
    ) throws
        -> SecretDetectionPolicy
    {
        var policy = SecretDetectionPolicy(
            exceptionKey: SecretExceptionKey(
                bytes: Data(repeating: 9, count: SecretExceptionKey.byteCount)))
        policy.allow(
            try #require(
                policy.makeException(
                    fullText: "x", matchedFragments: group.fragments, allowsFullText: false)))
        return policy
    }

    @Test(
        "An allowed query password never hides the login of another URL",
        arguments: [
            ("postgres://", "@db.local/x?sslpassword=changeit123"),
            ("https://", "@db.example.com/?password=Hunter2xyz9")
        ])
    func queryPasswordKeepsURLLogin(scheme: String, rest: String) throws {
        let detector = SensitiveDataDetector()
        let first = scheme + "app:" + "S3cretPass9" + rest
        let second = scheme + "root:" + "Pr0dR3alPw77" + rest
        let groups = detector.findingGroups(first)
        #expect(groups.count == 2)
        #expect(groups.first?.fragments == [first])
        for group in groups {
            #expect(detector.shouldConceal(second, policy: try allowing(group)))
        }
    }

    @Test("URLs that share a query password keep their logins in separate findings")
    func sharedQueryPasswordKeepsLoginsApart() throws {
        let detector = SensitiveDataDetector()
        let query = "sslpassword=" + "changeit123"
        let app = "postgres://app:" + "S3cretPass9@db.local/x?" + query
        let root = "postgres://root:" + "Pr0dR3alPw77@prod.host/x?" + query
        let groups = detector.findingGroups("\(app)\n\(root)\nkey \(awsKey)")
        #expect(groups.map(\.fragments) == [[app], [query], [root], [awsKey]])
        #expect(groups.map(\.lines) == [[1], [1, 2], [2], [3]])
        for group in groups where group.fragments != [root] {
            #expect(detector.shouldConceal(root, policy: try allowing(group)))
        }
    }

    @Test("Overlapping matches with different passwords are separate findings")
    func overlappingPasswordsStaySeparate() throws {
        let detector = SensitiveDataDetector()
        let login = "postgres://joe:" + "fvLV3xm3ctUZ@db.host.com/x"
        let assignment = "password: " + "w2Xgg2b7XlzP"
        let groups = detector.findingGroups("\(login);\(assignment)")
        #expect(groups.count == 2)
        let (first, second) = (try #require(groups.first), try #require(groups.last))
        #expect(detector.shouldConceal(assignment, policy: try allowing(first)))
        #expect(detector.shouldConceal(login, policy: try allowing(second)))
    }

    @Test("Passwords that differ only in punctuation or accents are separate findings")
    func nearlyEqualPasswordsStaySeparate() {
        let base = "S3cret" + "Pass9"
        for other in [base + "!", "S3cre\u{0301}tPass9"] {
            let groups = SensitiveDataDetector().findingGroups(
                "password=\(base)\npassword=\(other)")
            #expect(groups.count == 2, "\(other)")
        }
    }

    @Test("A password that only resembles a token elsewhere is a separate finding")
    func lookalikePasswordStaysSeparate() {
        let lookalike = "ghp-" + githubTok.dropFirst(4)
        let groups = SensitiveDataDetector().findingGroups("password=\(lookalike)\n\(githubTok)")
        #expect(groups.map(\.lines) == [[1], [2]])
    }

    @Test("One password in an assignment and a URL is one finding")
    func samePasswordInTwoPlacesIsOneFinding() {
        let password = "S3cret" + "Pass9"
        let groups = SensitiveDataDetector().findingGroups(
            "password=\(password)\npostgres://app:\(password)@db.local/x")
        #expect(groups.map(\.lines) == [[1, 2]])
    }

    @Test("An Authorization value with more than a token in it is a separate finding")
    func authorizationAroundTokenStaysSeparate() throws {
        let detector = SensitiveDataDetector()
        let groups = detector.findingGroups("Authorization: Bearer extra99.\(githubTok)")
        #expect(groups.count == 2)
        let header = try #require(groups.first { $0.primaryCategory == .authorizationHeader })
        #expect(detector.shouldConceal(githubTok, policy: try allowing(header)))
    }

    @Test(
        "A password match that encloses another secret is a separate finding",
        arguments: ["password=hunter2xyz&key=", "https://app:Hunter2xyz9@db.example.com/?key="])
    func enclosingPasswordStaysSeparate(prefix: String) throws {
        let detector = SensitiveDataDetector()
        let groups = detector.findingGroups(prefix + awsKey)
        #expect(Set(groups.map(\.primaryCategory)) == [.awsAccessKey, .probablePassword])
        #expect(groups.count == 2)
        let aws = try #require(groups.first { $0.primaryCategory == .awsAccessKey })
        let password = try #require(groups.first { $0.primaryCategory == .probablePassword })
        #expect(aws.fragments == [awsKey])
        #expect(detector.shouldConceal(awsKey, policy: try allowing(password)))
        #expect(detector.shouldConceal(prefix + awsKey, policy: try allowing(aws)))
    }

    @Test("A token used as the password is one finding, not two")
    func tokenAsPasswordIsOneFinding() {
        for text in [
            "password=\(githubTok)", "password: \"\(githubTok)\",", "password=\(githubTok),",
            "(password=\(githubTok))",
            "https://app:\(githubTok)@github.com/a/b"
        ] {
            let groups = SensitiveDataDetector().findingGroups(text)
            #expect(groups.map(\.categories) == [[.githubToken, .probablePassword]], "\(text)")
        }
    }

    @Test(
        "A clip that only assigns a token is one finding, so allowing it clears the clip",
        arguments: [
            "GITHUB_TOKEN=", "API_KEY=", "key=", "token:", "api-key:", "user:", "TOKEN=\u{200B}"
        ])
    func assignedTokenIsOneFinding(prefix: String) throws {
        let detector = SensitiveDataDetector()
        let token = "ghp_" + "aB3dE6gH9jK2mN5pQ8sT1vW4yZ7bC0eF3hJ6"
        let text = prefix + token
        let groups = detector.findingGroups(text)
        #expect(groups.map(\.categories) == [[.githubToken, .probablePassword]])
        #expect(groups.first?.fragments.contains(token) == true)
        let group = try #require(groups.first)
        #expect(!detector.shouldConceal(text, policy: try allowing(group)))
        #expect(detector.shouldConceal(awsKey, policy: try allowing(group)))
    }

    @Test(
        "A password that only contains a separator is not the token inside it",
        arguments: ["Xk9$mQ=", "Xk9#mQ:", "custom://", "left=Right9$"])
    func separatorInsidePasswordStaysSeparate(prefix: String) throws {
        let detector = SensitiveDataDetector()
        let text = prefix + githubTok
        let groups = detector.findingGroups(text)
        #expect(groups.count == 2)
        let token = try #require(groups.first { $0.primaryCategory == .githubToken })
        #expect(token.fragments == [githubTok])
        #expect(detector.shouldConceal(text, policy: try allowing(token)))
    }

    @Test("A whole-clip password keeps its full text as the fragment")
    func assignmentKeepsWholeFragment() {
        for text in ["SOME_NAME=" + "aB3$dE6gH9!jK", "aB3dE6gH9jK2+mN5pQ=="] {
            let groups = SensitiveDataDetector().findingGroups(text)
            #expect(groups.map(\.fragments) == [[text]], "\(text)")
        }
    }

    @Test("A header token followed by a full stop is one finding")
    func headerTokenWithFullStopIsOneFinding() {
        let groups = SensitiveDataDetector().findingGroups("Use Bearer \(githubTok). Done")
        #expect(groups.map(\.categories) == [[.githubToken, .authorizationHeader]])
    }

    @Test("Two cards in one digit run are two findings")
    func twoCardsInOneRun() throws {
        let detector = SensitiveDataDetector()
        let (first, second) = ("4111" + " 1111 1111 1111", "5500" + " 0000 0000 0004")
        let groups = detector.findingGroups("\(first) \(second)")
        #expect(groups.map(\.fragments) == [["4111111111111111"], ["5500000000000004"]])
        #expect(detector.shouldConceal(second, policy: try allowing(groups[0])))
        #expect(detector.shouldConceal(first, policy: try allowing(groups[1])))
    }

    @Test("A split secret next to a clean one is its own finding, placed in the raw text")
    func splitNextToClean() throws {
        let detector = SensitiveDataDetector()
        let split = "AKIA\u{200B}" + "I44QH8DHBEXAMPLE"
        let text = "\u{200B}👍🏽 a=\(split) b=\(awsKey)"
        let groups = detector.findingGroups(text)
        #expect(groups.count == 2)
        let spans = groups.flatMap(\.spanOffsets).map {
            (text as NSString).substring(with: NSRange($0))
        }
        #expect(spans == [split, awsKey])
        #expect(detector.shouldConceal(awsKey, policy: try allowing(groups[0])))
        #expect(!detector.shouldConceal("note \(split) done", policy: try allowing(groups[0])))
        #expect(detector.shouldConceal(split, policy: try allowing(groups[1])))
    }

    @Test("One secret seen with and without its invisible scalars is one finding")
    func secretFoundByBothReadings() {
        let padding = String(repeating: "\u{200B}", count: 60)
        let splitToken = "ghp_\u{200B}" + githubTok.dropFirst(4)
        #expect(SensitiveDataDetector().findingGroups("\(padding) key \(awsKey)").count == 1)
        // The raw text shows only the first password, never the token.
        for key in ["password", "pass\u{200B}word"] {
            let groups = SensitiveDataDetector().findingGroups(
                "\(padding) set \(key)=\(splitToken)")
            #expect(groups.map(\.categories) == [[.githubToken, .probablePassword]], "\(key)")
        }
    }
}
