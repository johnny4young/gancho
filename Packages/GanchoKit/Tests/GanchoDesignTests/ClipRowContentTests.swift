import Foundation
import GanchoKit
import Testing

@testable import GanchoDesign

@Suite("ClipRowContent — a row shows the clip itself, then describes it")
struct ClipRowContentTests {
    private func row(
        _ kind: ClipContentKind, _ preview: String, title: String = "",
        imageInfo: ClipImageInfo? = nil, masking: ClipRowContent.Masking = .none
    ) -> ClipRowContent {
        ClipRowContent(
            item: ClipItem(
                kind: kind, title: title, preview: preview, contentHash: "h", imageInfo: imageInfo),
            masking: masking)
    }

    @Test("A link leads with its host; scheme and www. are dropped; the title describes it")
    func link() {
        let titled = row(.url, "https://www.gancho.app/launch/press-kit", title: "Press kit")
        #expect(titled.headline == .link(host: "gancho.app", path: "/launch/press-kit"))
        #expect(titled.details == [.verbatim("Press kit")])

        let bare = row(.url, "https://example.com/")
        #expect(bare.headline == .link(host: "example.com", path: nil))
        #expect(bare.details.isEmpty, "no title: nothing is invented")
        #expect(row(.url, "not a url").headline == .text("not a url"))
    }

    @Test("A colour is its value; the description is the other notation")
    func colour() {
        let hex = row(.color, "#FF6B4A", title: "Launch coral")
        #expect(hex.headline == .value("#FF6B4A"))
        #expect(hex.details == [.verbatim("Launch coral"), .verbatim("rgb 255 107 74")])
        #expect(row(.color, "rgb(255, 107, 74)").details == [.verbatim("#FF6B4A")])
        #expect(row(.color, "not a colour").details.isEmpty)
    }

    @Test("Code is its first line; lines are counted only when the preview is the whole clip")
    func code() {
        let short = row(.code, "let launch = Date.now\nprint(launch)\nexit(0)")
        #expect(short.headline == .code("let launch = Date.now"))
        #expect(short.details == [.lines(3)])
        #expect(row(.code, "let x = 1").details.isEmpty, "one line needs no count")

        let cut = String(repeating: "a = 1\n", count: 40)
        let truncated = row(.code, String(cut.prefix(ClipRowContent.storedPreviewLimit)))
        #expect(truncated.details.isEmpty, "a truncated preview cannot be counted")
    }

    @Test("An image names itself by title, with the facts its header recorded")
    func image() {
        let info = ClipImageInfo(width: 2400, height: 1350, typeIdentifier: "public.png")
        let titled = row(.image, "Image (1.8 MB)", title: "launch-hero", imageInfo: info)
        #expect(titled.headline == .text("launch-hero"))
        #expect(
            titled.details == [.verbatim("PNG"), .verbatim("2400 × 1350"), .verbatim("1.8 MB")])

        let untitled = row(.image, "Image (public.png, 2048 bytes)")
        #expect(untitled.headline == .kindName(.image))
        #expect(untitled.details == [.verbatim("2 KB")])
        #expect(
            row(.image, "Image (1,8 MB)").details == [.verbatim("1,8 MB")],
            "a decimal comma is not a separator")
    }

    @Test("Text leads with its title or first line, then the next line and a count")
    func text() {
        let titled = row(.text, "Ship the onboarding fix\nThen the changelog", title: "Checklist")
        #expect(titled.headline == .text("Checklist"))
        #expect(titled.details == [.verbatim("Ship the onboarding fix"), .lines(2)])

        let untitled = row(.text, "First\n\nSecond")
        #expect(untitled.headline == .text("First"))
        #expect(untitled.details == [.verbatim("Second"), .lines(3)])
        #expect(row(.text, "One line").details.isEmpty)
    }

    @Test("A single file names its type; a list of files does not guess one")
    func file() {
        #expect(row(.fileReference, "Launch-plan.pdf").details == [.verbatim("PDF")])
        #expect(row(.fileReference, "a.pdf, b.png").details.isEmpty)
        #expect(row(.fileReference, "Makefile").details.isEmpty)
    }

    @Test(
        "A value kind is its value, described by its title or else its kind",
        arguments: [ClipContentKind.email, .phoneNumber, .address, .date, .trackingNumber])
    func values(_ kind: ClipContentKind) {
        #expect(row(kind, "value").headline == .text("value"))
        #expect(row(kind, "value").details == [.kindName(kind)])
        #expect(row(kind, "value", title: "Named").details == [.verbatim("Named")])
    }

    @Test("A protected clip shows its stored mask and kind, never its title or text")
    func storedMask() {
        let masked = row(.secret, "●●●● 4Q2v", title: "Private title", masking: .storedMask)
        #expect(masked.headline == .value("●●●● 4Q2v"))
        #expect(masked.details == [.kindName(.secret)])

        let unmasked = row(.secret, "sk_live_plaintext", masking: .storedMask)
        #expect(unmasked.headline == .value(ClipSafePresentation.masked), "not mask-shaped")
    }

    @Test("Private Mode shows three dots and no description", arguments: ClipContentKind.allCases)
    func hidden(_ kind: ClipContentKind) {
        let hidden = row(kind, "https://gancho.app/private", title: "Private", masking: .hidden)
        #expect(hidden.headline == .text(ClipSafePresentation.masked))
        #expect(hidden.details.isEmpty)
    }

    @Test("Hidden previews mask every clip; otherwise only protected clips are masked")
    func maskingFor() {
        let plain = ClipItem(kind: .text, title: "", preview: "hello", contentHash: "a")
        let secret = ClipItem(kind: .secret, title: "", preview: "●●●● 4Q2v", contentHash: "b")
        #expect(ClipRowContent.Masking.for(plain, previewsHidden: true) == .hidden)
        #expect(ClipRowContent.Masking.for(secret, previewsHidden: true) == .hidden)
        #expect(ClipRowContent.Masking.for(secret, previewsHidden: false) == .storedMask)
        #expect(ClipRowContent.Masking.for(plain, previewsHidden: false) == .none)
    }

    @Test("Floating surfaces drop a link's query and fragment but keep its path")
    func withoutLinkQuery() {
        let reset = row(.url, "https://www.gancho.app/reset/pass?token=abc123#step=2")
        #expect(reset.headline.withoutLinkQuery == .link(host: "gancho.app", path: "/reset/pass"))
        let fragment = row(.url, "https://auth.example.com/cb#access_token=xyz")
        #expect(fragment.headline.withoutLinkQuery == .link(host: "auth.example.com", path: "/cb"))
        let bare = row(.url, "https://example.com/?q=secret")
        #expect(bare.headline.withoutLinkQuery == .link(host: "example.com", path: nil))
        #expect(
            row(.url, "https://example.com").headline.withoutLinkQuery
                == .link(host: "example.com", path: nil))
        #expect(row(.text, "a?b").headline.withoutLinkQuery == .text("a?b"))
    }

    @Test("Only the first nine rows carry ⌘1–⌘9, the selected row included")
    func shortcutKey() {
        #expect(ClipShortcutBadge.key(number: 3) == 3)
        #expect(ClipShortcutBadge.key(number: 9) == 9)
        #expect(ClipShortcutBadge.key(number: 12) == nil)
        #expect(ClipShortcutBadge.key(number: nil) == nil)
        #expect(ClipShortcutBadge.label(number: 3, style: .commandNumber) == "⌘3")
        #expect(ClipShortcutBadge.label(number: 3, style: .plainNumber) == "3")
    }

    @Test("Redundant auto-titles are suppressed while distinct titles remain visible")
    func redundantTitleSuppression() {
        // Identical URL host/title
        let loopback = row(.url, "http://127.0.0.1", title: "127.0.0.1")
        #expect(loopback.headline == .link(host: "127.0.0.1", path: nil))
        #expect(loopback.details.isEmpty)

        // URL prefix auto-title
        let pr = row(
            .url, "https://github.com/johnny4young/portavoz/issues/411",
            title: "github.com/johnny4young")
        #expect(
            pr.headline == .link(host: "github.com", path: "/johnny4young/portavoz/issues/411"))
        #expect(pr.details.isEmpty)

        // Single-line text with prefix auto-title collapses to one line
        let oneLine = row(
            .text, "hay un feedback de tu plan en /Users/johnny4young/Personal",
            title: "hay un feedback de tu plan")
        #expect(
            oneLine.headline == .text("hay un feedback de tu plan en /Users/johnny4young/Personal"))
        #expect(oneLine.details.isEmpty)

        // Multiline text with redundant title falls through to line 2 instead of repeating line 1
        let multiline = row(
            .text, "First line of note\nSecond line details",
            title: "First line of note…")
        #expect(multiline.headline == .text("First line of note"))
        #expect(multiline.details == [.verbatim("Second line details"), .lines(2)])

        // Distinct user title stays on top with the clip below
        let named = row(.text, "/doctor prompt-audit", title: "Prompt-Audit Request")
        #expect(named.headline == .text("Prompt-Audit Request"))
        #expect(named.details == [.verbatim("/doctor prompt-audit")])

        // Short user titles (<= 3 chars) are not swallowed by substring match
        #expect(
            !ClipTitlePresentation.isRedundant(title: "PR", with: "Open a PR today", kind: .text))

        // JSON heuristic prefix is recognized as redundant
        let json = row(.json, "{\"app\":\"gancho\"}", title: "JSON · {\"app\":\"gancho\"}")
        #expect(json.details.isEmpty)
    }

    @Test("A title only repeats the headline on word boundaries, short ones only when equal")
    func redundancyNeedsWholeWords() {
        func redundant(_ title: String, _ headline: String) -> Bool {
            ClipTitlePresentation.isRedundant(title: title, with: headline, kind: .text)
        }
        #expect(!redundant("Hiring plan for Q3", "Hi"))
        #expect(!redundant("Plan", "Explanation of the budget"))
        #expect(!redundant("PR", "PR review today"))
        #expect(redundant("PR", "pr"))
        #expect(redundant("Meeting notes", "Meeting notes for Monday"))
        #expect(redundant("Meeting no…", "Meeting notes for Monday"))
    }

    @Test("A cut preview never claims its cut tail as the filename")
    func truncatedPathStaysText() {
        let full = "/Users/me/" + String(repeating: "deep-folder/", count: 12) + "report.md"
        let stored = String(full.prefix(ClipRowContent.storedPreviewLimit))
        #expect(row(.text, stored).headline == .text(stored))
        #expect(row(.fileReference, stored).headline == .text(stored))
    }

    @Test("The first line skips blank lines and reads only a bounded prefix")
    func firstLine() {
        #expect(ClipTitlePresentation.firstLine(of: "\n  \n  Hello  \nWorld") == "Hello")
        #expect(ClipTitlePresentation.firstLine(of: "").isEmpty)
        let huge = String(repeating: "a", count: 1_000_000)
        #expect(ClipTitlePresentation.firstLine(of: huge).count < huge.count)
    }

    @Test("A header never goes blank: a repeated title gives way to the first line")
    func headerStandIn() {
        func standIn(_ title: String, _ line: String) -> String? {
            ClipTitlePresentation.standIn(forTitle: title, firstLine: line, kind: .text)
        }
        #expect(standIn("First line of note…", "First line of note") == "First line of note")
        #expect(standIn("/Users/me/a/plan.md", "/Users/me/a/plan.md") == "plan.md")
        #expect(standIn("Groceries", "Milk and eggs") == nil)
        #expect(standIn("", "Milk and eggs") == nil)
    }

    @Test("File paths lead with filename and dim parent; slash commands stay plain text")
    func pathHeadlineAndGuardrails() {
        let full = "/Users/johnny4young/.gemini/antigravity/brain/6bd2d46e/plan-issue-519.md"
        let pathRow = row(.text, full, title: "/Users/johnny4young/.gemini/antigravity/brain/6b…")
        #expect(
            pathRow.headline
                == .path(
                    parent: "/Users/johnny4young/.gemini/antigravity/brain/6bd2d46e",
                    filename: "plan-issue-519.md"))
        #expect(
            pathRow.details
                == [.verbatim("/Users/johnny4young/.gemini/antigravity/brain/6bd2d46e")])

        let tilde = ClipPathParts(text: "~/Personal/notes.md")
        #expect(tilde == ClipPathParts(parent: "~/Personal", filename: "notes.md"))
        #expect(tilde?.fullPath == "~/Personal/notes.md")
        #expect(ClipPathParts(parent: "/", filename: "etc").fullPath == "/etc")
        let fileURL = ClipPathParts(text: "file:///Users/foo/My%20Docs/report.pdf")
        #expect(fileURL == ClipPathParts(parent: "/Users/foo/My Docs", filename: "report.pdf"))

        // Slash commands, URLs, and prose must never parse as file paths.
        #expect(ClipPathParts(text: "/doctor prompt-audit") == nil)
        #expect(ClipPathParts(text: "/goal run npx react-doctor@latest") == nil)
        #expect(ClipPathParts(text: "UI/UX design") == nil)
        #expect(ClipPathParts(text: "https://github.com/a/b") == nil)
        #expect(ClipPathParts(text: "/") == nil)
    }

    @Test("Tiles use outline glyphs")
    func tileGlyphs() {
        #expect(ClipTile.symbolName(for: .secret) == "lock")
        #expect(ClipTile.symbolName(for: .url) == ClipContentKind.url.symbolName)
        #expect(
            ClipContentKind.allCases.allSatisfy {
                !ClipTile.symbolName(for: $0).hasSuffix(".fill")
            })
    }

    @Test("Only a compact row's tile enlarges its glyph, not other small tiles")
    @MainActor
    func tileGlyphScale() {
        let item = ClipItem(kind: .text, preview: "x", contentHash: "h")
        // The menu-bar menu and drag preview draw 18 pt tiles.
        let menuTile = ClipTile(item: item, size: 18, previewsHidden: false)
        #expect(menuTile.glyphScale(lock: false) == 0.41)
        #expect(menuTile.glyphScale(lock: true) == 0.34)
        let compactTile = ClipTile(item: item, size: 16, previewsHidden: false, dense: true)
        #expect(compactTile.glyphScale(lock: false) == 0.58)
        #expect(compactTile.glyphScale(lock: true) == 0.5)
    }
}
