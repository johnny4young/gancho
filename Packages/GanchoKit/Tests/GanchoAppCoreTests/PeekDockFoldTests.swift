import Testing

@testable import GanchoAppCore

@Suite("Peek dock — reduced dock and fold order")
struct PeekDockFoldTests {
    private let text = [
        "preview-paste", "preview-paste-plain", "preview-pin", "preview-board", "preview-stack",
        "preview-context"
    ]

    private func rows(_ ids: [String]) -> [[String]] {
        PeekDockFold.tiers(for: ids).map(\.visible)
    }

    @Test("Text clips show only Paste and Plain in the dock; Pin/Board/Stack/Context live in ⌘K")
    func textShowsPrimaryAndPlain() {
        let tiers = rows(text)
        #expect(tiers == [["preview-paste", "preview-paste-plain"], ["preview-paste"]])
    }

    @Test("Image clips with OCR prefer Copy text as the single contextual dock verb")
    func imagePrefersCopyText() {
        let image = [
            "preview-paste", "preview-paste-plain", "image-copy-text", "preview-pin",
            "preview-board", "preview-stack"
        ]
        #expect(rows(image) == [["preview-paste", "image-copy-text"], ["preview-paste"]])
    }

    @Test("Color clips prefer Convert and detached peeks prefer Copy")
    func colorAndDetachedContextualVerbs() {
        let color = [
            "preview-paste", "preview-paste-plain", "preview-convert", "preview-pin"
        ]
        #expect(rows(color) == [["preview-paste", "preview-convert"], ["preview-paste"]])

        let detached = [
            "preview-paste", "preview-paste-plain", "preview-copy", "preview-pin"
        ]
        #expect(rows(detached) == [["preview-paste", "preview-copy"], ["preview-paste"]])
    }

    @Test("Return's verb never folds and empty input produces no tiers")
    func primaryStays() {
        #expect(rows(text).last == ["preview-paste"])
        #expect(rows(text).allSatisfy { $0.first == "preview-paste" })
        #expect(rows(["preview-pin", "preview-board"]) == [["preview-pin"]])
        #expect(rows(["preview-paste"]) == [["preview-paste"]])
        #expect(rows([]).isEmpty)
    }

    @Test("A verb outside the contextual priority list never reaches the dock")
    func unknownVerbsStayInActions() {
        let tiers = rows(["preview-paste", "future-verb", "preview-copy"])
        #expect(tiers == [["preview-paste", "preview-copy"], ["preview-paste"]])
        #expect(rows(["preview-paste", "future-verb"]) == [["preview-paste"]])
    }

    @Test("Every tier has at most two action buttons (three dock controls with Actions ⌘K)")
    func boundedDockBudget() {
        let allVerbs = [
            "preview-paste", "preview-paste-plain", "preview-copy", "preview-convert",
            "image-copy-text", "preview-pin", "preview-board", "preview-stack", "preview-context"
        ]
        let tiers = rows(allVerbs)
        #expect(tiers.allSatisfy { $0.count <= 2 })
        for (wider, narrower) in zip(tiers, tiers.dropFirst()) {
            #expect(narrower.count < wider.count)
        }
    }

    @Test("A short name for Return's verb is tried before folding the contextual verb")
    func shortPrimary() {
        let tiers = PeekDockFold.tiers(for: text, primaryHasShortTitle: true)
        #expect(tiers.count == rows(text).count * 2)
        #expect(
            tiers[0]
                == PeekDockFold.Tier(
                    visible: ["preview-paste", "preview-paste-plain"], shortPrimary: false))
        #expect(
            tiers[1]
                == PeekDockFold.Tier(
                    visible: ["preview-paste", "preview-paste-plain"], shortPrimary: true))
        #expect(tiers[2] == PeekDockFold.Tier(visible: ["preview-paste"], shortPrimary: false))
        #expect(tiers[3] == PeekDockFold.Tier(visible: ["preview-paste"], shortPrimary: true))
        #expect(PeekDockFold.tiers(for: text).allSatisfy { !$0.shortPrimary })
    }
}
