import ClipboardCore
import Foundation
import GanchoAI
import GanchoKit
import Testing

@testable import GanchoAppCore

/// Covers the capture→ClipItem mapping moved out of the macOS shell: one case
/// per payload branch plus the two secret-toggle branches. Deterministic and
/// pure — real `RuleClassifier()` / `SensitiveDataDetector()` (both are
/// zero-arg, on-device, no network), no store, no timers.
@Suite("ClipItemFactory — capture → ClipItem mapping")
struct ClipItemFactoryTests {
    private let classifier = RuleClassifier()
    private let detector = SensitiveDataDetector()

    @Test("A card after an order number receives sensitive capture policy")
    func cardAfterOrderNumberIsSensitive() throws {
        let raw = "order 1234 5678 9012 3456; card 4111 1111 1111 1111"
        let (item, _) = make(PasteboardCapture(text: raw))

        #expect(item.isSensitive)
        let lifetime = try #require(item.expiresAt).timeIntervalSince(item.createdAt)
        #expect(abs(lifetime - 600) < 1, "a secret lives for the configured lifetime")
        #expect(!item.preview.contains("4111 1111 1111 1111"))
        #expect(item.preview.hasPrefix("●●●●"))
    }

    private func make(
        _ capture: PasteboardCapture, detectSecrets: Bool = true,
        sourceDeviceName: String? = nil
    ) -> (ClipItem, ClipContent?) {
        ClipItemFactory.make(
            from: capture, classifier: classifier, detector: detector,
            sensitiveLifetime: 600, detectSecrets: detectSecrets,
            sourceDeviceName: sourceDeviceName)
    }

    @Test("Image payload → .image kind, byte-size preview, binary content")
    func imagePayload() {
        let data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let (item, content) = make(
            PasteboardCapture(payload: .image(data: data, typeIdentifier: "public.png")))

        #expect(item.kind == .image)
        #expect(item.preview == "Image (\(ByteSize.formatted(data.count)))")
        #expect(!item.isSensitive)
        #expect(content == .binary(data: data, typeIdentifier: "public.png"))
    }

    @Test("Plain-text URL → .url kind, tracking-stripped preview, text content")
    func urlPayload() {
        // The classifier tags a whole-string link as `.url`; canonicalization
        // then strips the tracking parameter, so preview and content are the
        // cleaned URL — proving the normalize step ran (non-vacuous).
        let raw = "https://example.com/path?q=1&utm_source=news"
        let clean = "https://example.com/path?q=1"
        let (item, content) = make(PasteboardCapture(text: raw))

        #expect(item.kind == .url)
        #expect(item.preview == clean)
        #expect(content == .text(clean))
        #expect(!item.isSensitive)
    }

    @Test("File references → .fileReference kind, joined names, fileReferences content")
    func fileReferencesPayload() {
        let urls = [
            URL(fileURLWithPath: "/tmp/report.pdf"),
            URL(fileURLWithPath: "/tmp/notes.txt")
        ]
        let (item, content) = make(PasteboardCapture(payload: .fileReferences(urls)))

        #expect(item.kind == .fileReference)
        #expect(item.preview == "report.pdf, notes.txt")
        #expect(content == .fileReferences(["/tmp/report.pdf", "/tmp/notes.txt"]))
    }

    @Test("A bare JWT masks its stored preview and receives a 30-minute default expiry")
    func bareJWTMaskedButNotSensitive() throws {
        // The classifier tags a bare JWT as `.jwt` and masks its stored preview
        // while keeping `isSensitive = false` so local Decode JWT keeps working
        // until the short default expiry runs out.
        let jwt =
            "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9"
            + ".eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkpvaG4gRG9lIn0"
            + ".SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"
        let fixedNow = Date(timeIntervalSince1970: 1_750_000_000)
        let (item, content) = ClipItemFactory.make(
            from: PasteboardCapture(text: jwt), classifier: classifier, detector: detector,
            sensitiveLifetime: 600, now: fixedNow, sourceDeviceName: nil)

        #expect(item.kind == .jwt)
        #expect(!item.isSensitive)
        #expect(item.expiresAt == fixedNow.addingTimeInterval(ClipItemFactory.defaultJWTLifetime))
        #expect(item.preview.hasPrefix("●●●●"))
        #expect(!item.preview.contains("eyJ"), "the token never appears in the stored preview")
        #expect(content == .text(jwt))
    }

    @Test("A bare JWT is masked and bounded even with secret detection off")
    func bareJWTMaskedWithDetectionOff() {
        let jwt =
            "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9"
            + ".eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkpvaG4gRG9lIn0"
            + ".SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"
        let fixedNow = Date(timeIntervalSince1970: 1_750_000_000)
        let (item, _) = ClipItemFactory.make(
            from: PasteboardCapture(text: jwt), classifier: classifier, detector: detector,
            sensitiveLifetime: 600, detectSecrets: false, now: fixedNow, sourceDeviceName: nil)

        #expect(item.kind == .jwt)
        #expect(!item.isSensitive)
        #expect(item.expiresAt == fixedNow.addingTimeInterval(ClipItemFactory.defaultJWTLifetime))
        #expect(item.preview.hasPrefix("●●●●"))
        #expect(!item.preview.contains("eyJ"))
    }

    @Test("Dotted non-JWT text stays ordinary text with no JWT expiry")
    func dottedNonJWTTextHasNoExpiry() {
        let (item, _) = make(PasteboardCapture(text: "alpha.beta.gamma"))
        #expect(item.kind == .text)
        #expect(!item.isSensitive)
        #expect(item.expiresAt == nil)
    }

    @Test("detectSecrets:false leaves a secret-looking clip un-flagged")
    func secretsToggledOff() {
        // A GitHub-token shape, split mid-literal so the source carries no
        // contiguous scannable token. With detection off, the masking/flagging
        // step is skipped entirely — the clip stays plain text.
        let token = "ghp_abcdefghijklmno" + "pqrstuvwxyz0123456789"
        let (item, content) = make(PasteboardCapture(text: token), detectSecrets: false)

        #expect(!item.isSensitive)
        #expect(item.kind != .secret)
        #expect(item.preview == token)
        #expect(content == .text(token))
    }

    @Test("Every payload branch stamps the capture's device provenance")
    func deviceProvenanceStampedOnEveryBranch() {
        // One capture per factory branch: image, file references, rich text,
        // and the plain-text default — the stamp must not depend on payload
        // shape, or a branch added later could silently drop provenance.
        let captures: [PasteboardCapture] = [
            PasteboardCapture(payload: .image(data: Data([0x01]), typeIdentifier: "public.png")),
            PasteboardCapture(payload: .fileReferences([URL(fileURLWithPath: "/tmp/a.txt")])),
            PasteboardCapture(payload: .richText(rtf: Data("{\\rtf1 x}".utf8), plainText: "x")),
            PasteboardCapture(text: "plain words")
        ]
        for capture in captures {
            let (item, _) = make(capture, sourceDeviceName: "Johnny's Mac")
            #expect(item.sourceDeviceName == "Johnny's Mac")
        }
        // A nil name stays nil — no branch invents provenance.
        let (bare, _) = make(PasteboardCapture(text: "plain words"), sourceDeviceName: nil)
        #expect(bare.sourceDeviceName == nil)
    }

    @Test("detectSecrets:true on rich text flags it and stores masked text, not the RTF")
    func secretsFlaggedPrefersText() {
        // Same synthetic token, delivered as rich text so the sensitive branch's
        // content choice is observable: a flagged rich clip stores `.text` (the
        // plain payload), NEVER the `.rtf` binary that would carry the secret.
        let token = "ghp_abcdefghijklmno" + "pqrstuvwxyz0123456789"
        let rtf = Data("{\\rtf1 secret}".utf8)
        let (item, content) = make(
            PasteboardCapture(payload: .richText(rtf: rtf, plainText: token)))

        #expect(item.isSensitive)
        #expect(item.kind == .secret)
        // Masked preview: bullets + the last 4 non-whitespace characters.
        #expect(item.preview == "●●●● 6789")
        #expect(!item.preview.contains("ghp_"))
        #expect(content == .text(token))
    }
}
