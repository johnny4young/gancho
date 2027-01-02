import Foundation
import GanchoKit
import Testing

@testable import GanchoAppCore

@MainActor
@Suite("Open clip session")
struct OpenClipSessionTests {
    private let opened = ClipItem(
        updatedAt: Date(timeIntervalSince1970: 100), title: "Old", preview: "synthetic value",
        contentHash: "open-clip")

    @Test("A clip marked as secret stays masked when a view passes its old snapshot")
    func updatedCopyWins() {
        let session = OpenClipSession(clipID: opened.id, linkedClip: opened)
        var marked = opened
        marked.isSensitive = true
        marked.updatedAt = Date(timeIntervalSince1970: 200)
        session.updatedItem = marked

        #expect(session.current(opened).isSensitive)

        var newer = marked
        newer.title = "Edited elsewhere"
        newer.updatedAt = Date(timeIntervalSince1970: 300)
        #expect(session.current(newer) == newer)

        let other = ClipItem(
            updatedAt: Date(timeIntervalSince1970: 100), preview: "another", contentHash: "other")
        #expect(session.current(other) == other)
    }

    @Test("A save that ends after another clip opened leaves that clip's edit alone")
    func lateSaveKeepsTheOtherEdit() async {
        let first = OpenClipSession(clipID: UUID())
        first.title.draft = "first"
        let second = OpenClipSession(clipID: UUID())

        await first.save(\.title) { text in
            #expect(text == "first")
            #expect(first.title.isSaving)
            second.title.draft = "second"
            return true
        }

        #expect(first.title == OpenClipSession.Edit())
        #expect(second.title.draft == "second")
    }

    @Test("A failed save keeps the edit open and says so; a second tap does not save twice")
    func failedSaveKeepsTheEdit() async {
        let session = OpenClipSession(clipID: opened.id)
        session.content.draft = "unsaved"
        var writes = 0

        await session.save(\.content) { _ in
            writes += 1
            await session.save(\.content) { _ in
                writes += 1
                return true
            }
            return false
        }

        #expect(writes == 1)
        #expect(session.content.draft == "unsaved")
        #expect(session.content.saveFailed)
        #expect(!session.content.isSaving)
    }
}
