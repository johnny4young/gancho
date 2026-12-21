import Foundation
import GanchoKit
import Testing

@testable import GanchoAppCore

private actor QuickOpenReader {
    var snapshots: [ClipItem?]
    let body: ClipContent

    init(_ snapshots: [ClipItem?], body: ClipContent) {
        self.snapshots = snapshots
        self.body = body
    }

    func metadata(_ id: UUID) -> ClipItem? {
        snapshots.isEmpty ? nil : snapshots.removeFirst()
    }

    func content(_ id: UUID) -> ClipContent? { body }
}

@Suite("Clip quick-open target resolution")
struct ClipQuickOpenTargetTests {
    private let home = "/Users/tester"

    @Test("Accepts http and https URLs over 300 chars without truncating to preview length")
    func resolvesLongWebURLs() {
        let longPath = String(repeating: "segment/", count: 42) + "page?q=1&ref=top#end"
        let fullURL = "https://docs.example.com/\(longPath)"
        #expect(fullURL.count > 300)

        let truncatedPreview = String(fullURL.prefix(120))
        let item = ClipItem(kind: .url, preview: truncatedPreview, contentHash: "long-url")

        #expect(ClipQuickOpenTarget.canOfferOpenURL(item: item, previewsHidden: false))
        #expect(!ClipQuickOpenTarget.canOfferRevealInFinder(item: item, previewsHidden: false))
        let resolved = ClipQuickOpenTarget.resolve(
            item: item, content: .text(fullURL), previewsHidden: false, homeDirectory: home)
        #expect(resolved == .url(URL(string: fullURL)!))

        let httpItem = ClipItem(
            kind: .url, preview: "http://localhost:8080/health", contentHash: "http-url")
        #expect(ClipQuickOpenTarget.canOfferOpenURL(item: httpItem, previewsHidden: false))
        #expect(
            ClipQuickOpenTarget.resolve(
                item: httpItem, content: .text("http://localhost:8080/health"),
                previewsHidden: false, homeDirectory: home)
                == .url(URL(string: "http://localhost:8080/health")!))
    }

    @Test(
        "Rejects non-http(s) URL schemes, hostless URLs, whitespace, and NUL",
        arguments: [
            "javascript:alert(1)",
            "file:///Users/tester/secret.txt",
            "data:text/plain;base64,SGVsbG8=",
            "ssh://git@github.com/org/repo",
            "mailto:user@example.com",
            "tel:+15551234567",
            "https://",
            "http:///path-without-host",
            "https://example.com/has space",
            "https://example.com/line1\nhttps://example.com/line2",
            "https://example.com/bad\u{0}byte"
        ])
    func rejectsUnsafeOrInvalidURLs(raw: String) {
        let item = ClipItem(kind: .url, preview: String(raw.prefix(120)), contentHash: "bad-url")
        #expect(ClipQuickOpenTarget.webURL(from: raw) == nil)
        if !raw.lowercased().hasPrefix("file://") {
            #expect(!ClipQuickOpenTarget.canOfferOpenURL(item: item, previewsHidden: false))
            #expect(
                ClipQuickOpenTarget.resolve(
                    item: item, content: .text(raw), previewsHidden: false, homeDirectory: home)
                    == nil)
        } else {
            #expect(!ClipQuickOpenTarget.canOfferOpenURL(item: item, previewsHidden: false))
        }
    }

    @Test("Resolves single and multi-file .fileReferences and deduplicates")
    func resolvesFileReferences() {
        let item = ClipItem(
            kind: .fileReference, preview: "a.txt + b.txt", contentHash: "multi-file")
        #expect(ClipQuickOpenTarget.canOfferRevealInFinder(item: item, previewsHidden: false))
        #expect(!ClipQuickOpenTarget.canOfferOpenURL(item: item, previewsHidden: false))

        let resolved = ClipQuickOpenTarget.resolve(
            item: item,
            content: .fileReferences([
                "/tmp/a.txt",
                "~/Documents/report.pdf",
                "/tmp/a.txt",
                "../relative.txt",
                "//server/share/file.txt",
                "/tmp/bad\u{0}name"
            ]),
            previewsHidden: false,
            homeDirectory: home)
        #expect(
            resolved
                == .localPaths([
                    URL(fileURLWithPath: "/tmp/a.txt").standardizedFileURL,
                    URL(fileURLWithPath: "/Users/tester/Documents/report.pdf").standardizedFileURL
                ]))
    }

    @Test("Resolves single-line absolute, tilde, and local file:// text paths")
    func resolvesLocalTextPaths() {
        let absPath = "/Users/tester/Personal/notes.md"
        let absItem = ClipItem(kind: .text, preview: absPath, contentHash: "abs-path")
        #expect(ClipQuickOpenTarget.canOfferRevealInFinder(item: absItem, previewsHidden: false))
        #expect(
            ClipQuickOpenTarget.resolve(
                item: absItem, content: .text(absPath), previewsHidden: false, homeDirectory: home)
                == .localPaths([URL(fileURLWithPath: absPath).standardizedFileURL]))

        let tildePath = "~/Documents/plan.md"
        let tildeItem = ClipItem(kind: .text, preview: tildePath, contentHash: "tilde-path")
        #expect(ClipQuickOpenTarget.canOfferRevealInFinder(item: tildeItem, previewsHidden: false))
        #expect(
            ClipQuickOpenTarget.resolve(
                item: tildeItem, content: .text(tildePath), previewsHidden: false,
                homeDirectory: home)
                == .localPaths([
                    URL(fileURLWithPath: "/Users/tester/Documents/plan.md").standardizedFileURL
                ]))

        let fileURL = "file://localhost/Users/tester/My%20Docs/spec.pdf"
        let fileURLItem = ClipItem(kind: .text, preview: fileURL, contentHash: "file-url")
        #expect(
            ClipQuickOpenTarget.canOfferRevealInFinder(item: fileURLItem, previewsHidden: false))
        #expect(
            ClipQuickOpenTarget.resolve(
                item: fileURLItem, content: .text(fileURL), previewsHidden: false,
                homeDirectory: home)
                == .localPaths([
                    URL(fileURLWithPath: "/Users/tester/My Docs/spec.pdf").standardizedFileURL
                ]))
    }

    @Test(
        "Rejects prose, relative paths, UNC //, slash commands, multiline, NUL, and ~user",
        arguments: [
            "UI/UX design",
            "./relative.txt",
            "../parent.txt",
            "//network-host/share/file.txt",
            "/doctor prompt-audit",
            "/",
            "/tmp/.",
            "/tmp/..",
            "/tmp/a.txt\n/tmp/b.txt",
            "/tmp/bad\u{0}file.txt",
            "~root/secret.txt",
            "~otheruser/notes.md",
            "file://evil.example/share/doc.pdf"
        ])
    func rejectsNonActionablePaths(raw: String) {
        let item = ClipItem(kind: .text, preview: raw, contentHash: "non-path")
        #expect(!ClipQuickOpenTarget.canOfferRevealInFinder(item: item, previewsHidden: false))
        #expect(
            ClipQuickOpenTarget.resolve(
                item: item, content: .text(raw), previewsHidden: false, homeDirectory: home)
                == nil)
    }

    @Test("Blocks both eligibility and resolution for masked clips and when previews are hidden")
    func blocksMaskedAndHiddenPreviews() {
        let urlItem = ClipItem(
            kind: .url, preview: "https://example.com/path", contentHash: "u1")
        let sensitiveURL = ClipItem(
            kind: .url, preview: "https://example.com/secret", contentHash: "u2",
            isSensitive: true)
        let secretPath = ClipItem(
            kind: .secret, preview: "/Users/tester/.ssh/id_ed25519", contentHash: "s1")
        let fileRef = ClipItem(
            kind: .fileReference, preview: "doc.pdf", contentHash: "f1", isSensitive: true)

        #expect(!ClipQuickOpenTarget.canOfferOpenURL(item: urlItem, previewsHidden: true))
        #expect(
            ClipQuickOpenTarget.resolve(
                item: urlItem, content: .text("https://example.com/path"), previewsHidden: true,
                homeDirectory: home) == nil)
        #expect(!ClipQuickOpenTarget.canOfferOpenURL(item: sensitiveURL, previewsHidden: false))
        #expect(
            ClipQuickOpenTarget.resolve(
                item: sensitiveURL, content: .text("https://example.com/secret"),
                previewsHidden: false, homeDirectory: home) == nil)
        #expect(
            !ClipQuickOpenTarget.canOfferRevealInFinder(item: secretPath, previewsHidden: false))
        #expect(
            ClipQuickOpenTarget.resolve(
                item: secretPath, content: .text("/Users/tester/.ssh/id_ed25519"),
                previewsHidden: false, homeDirectory: home) == nil)
        #expect(!ClipQuickOpenTarget.canOfferRevealInFinder(item: fileRef, previewsHidden: false))
        #expect(
            ClipQuickOpenTarget.resolve(
                item: fileRef, content: .fileReferences(["/tmp/doc.pdf"]), previewsHidden: false,
                homeDirectory: home) == nil)
    }

    @Test("Load rejects a clip that turns sensitive or changes while its content is read")
    func loadRechecksTheClipAfterTheContentRead() async {
        let item = ClipItem(kind: .url, preview: "https://example.com/a", contentHash: "u1")
        var nowSensitive = item
        nowSensitive.isSensitive = true
        var edited = item
        edited.updatedAt = item.updatedAt.addingTimeInterval(1)
        let body = ClipContent.text("https://example.com/a")

        for after in [nowSensitive, edited] {
            let reader = QuickOpenReader([item, after], body: body)
            let outcome = await ClipQuickOpenTarget.load(
                id: item.id, metadata: { await reader.metadata($0) },
                content: { await reader.content($0) }, homeDirectory: home)
            #expect(outcome == .unavailable)
        }
        let reader = QuickOpenReader([item, item], body: body)
        let outcome = await ClipQuickOpenTarget.load(
            id: item.id, metadata: { await reader.metadata($0) },
            content: { await reader.content($0) }, homeDirectory: home)
        #expect(outcome == .target(.url(URL(string: "https://example.com/a")!)))
    }

    @Test("Load tells an unreadable clip apart from one with nothing to open")
    func loadSeparatesUnavailableFromNotActionable() async {
        let item = ClipItem(kind: .text, preview: "plain words", contentHash: "t1")
        let plain = QuickOpenReader([item, item], body: .text("plain words"))
        let notActionable = await ClipQuickOpenTarget.load(
            id: item.id, metadata: { await plain.metadata($0) },
            content: { await plain.content($0) }, homeDirectory: home)
        #expect(notActionable == .notActionable)

        let gone = QuickOpenReader([nil], body: .text("plain words"))
        let unavailable = await ClipQuickOpenTarget.load(
            id: item.id, metadata: { await gone.metadata($0) },
            content: { await gone.content($0) }, homeDirectory: home)
        #expect(unavailable == .unavailable)
    }

    @Test("A readable clip with nothing to act on never reads as unavailable")
    func toastSeparatesUnavailableFromNothingToOpen() {
        let url = ClipQuickOpenTarget.LoadOutcome.target(.url(URL(string: "https://example.com")!))
        let file = ClipQuickOpenTarget.LoadOutcome.target(
            .localPaths([URL(fileURLWithPath: "/tmp/a.txt")]))
        #expect(QuickOpenGuard.Action.openURL.toast(for: url) == nil)
        #expect(QuickOpenGuard.Action.revealInFinder.toast(for: file) == nil)
        #expect(QuickOpenGuard.Action.openURL.toast(for: .unavailable) == .clipUnavailable)
        #expect(QuickOpenGuard.Action.revealInFinder.toast(for: .unavailable) == .clipUnavailable)
        #expect(QuickOpenGuard.Action.openURL.toast(for: .notActionable) == .couldNotOpenURL)
        #expect(QuickOpenGuard.Action.openURL.toast(for: file) == .couldNotOpenURL)
        #expect(QuickOpenGuard.Action.revealInFinder.toast(for: .notActionable) == .noFileToReveal)
        #expect(QuickOpenGuard.Action.revealInFinder.toast(for: url) == .noFileToReveal)
    }

    @Test("A second request for the same action is ignored while one is in flight")
    func guardIgnoresARepeatedActionUntilItFinishes() {
        var gate = QuickOpenGuard()
        let first = gate.begin(.openURL, presentation: 1)
        #expect(first != nil)
        #expect(gate.begin(.openURL, presentation: 1) == nil)
        #expect(gate.begin(.revealInFinder, presentation: 1) != nil)
        gate.finish(first!)
        #expect(gate.begin(.openURL, presentation: 1) != nil)
    }

    @Test("Only the presentation that started the action may dismiss the panel")
    func guardDismissesOnlyTheStartingPresentation() {
        var gate = QuickOpenGuard()
        let ticket = gate.begin(.revealInFinder, presentation: 3)!
        #expect(gate.mayDismissPanel(ticket, presentation: 3))
        #expect(!gate.mayDismissPanel(ticket, presentation: 4))
    }

    @Test("Percent-encoded NUL or newline in a file URL never yields a path")
    func rejectsDecodedControlCharacters() {
        let item = ClipItem(kind: .fileReference, preview: "a.txt", contentHash: "f9")
        for raw in ["file:///tmp/a%0Ab.txt", "file:///tmp/a%00b.txt", "file:///tmp/a%0Db.txt"] {
            #expect(ClipQuickOpenTarget.localPathURL(from: raw, homeDirectory: home) == nil)
            #expect(
                ClipQuickOpenTarget.resolve(
                    item: item, content: .fileReferences([raw]), previewsHidden: false,
                    homeDirectory: home) == nil)
        }
    }
}
