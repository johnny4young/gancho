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
        let session = OpenClipSession(clipID: opened.id, item: opened)
        var marked = opened
        marked.isSensitive = true
        marked.updatedAt = Date(timeIntervalSince1970: 200)
        session.item = marked

        #expect(session.current(opened).isSensitive)

        var newer = marked
        newer.title = "Edited elsewhere"
        newer.updatedAt = Date(timeIntervalSince1970: 300)
        #expect(session.current(newer) == newer)

        let other = ClipItem(
            updatedAt: Date(timeIntervalSince1970: 100), preview: "another", contentHash: "other")
        #expect(session.current(other) == other)
    }

    @Test("A clip past the loaded page stays open, with what changed in the store")
    func storedCopyWinsOffThePage() async throws {
        let store = InMemoryClipboardStore()
        try await store.insert(opened, content: .text("synthetic value"))
        let session = OpenClipSession(clipID: opened.id, item: opened)
        #expect(session.resolve(in: []) == opened)

        // Marked as secret from another screen, which knows no session.
        var marked = opened
        marked.isSensitive = true
        marked.updatedAt = Date(timeIntervalSince1970: 200)
        try await store.delete(id: opened.id)
        try await store.insert(marked, content: .text("synthetic value"))
        #expect(await session.refresh(from: store))
        #expect(session.resolve(in: [])?.isSensitive == true)
        #expect(session.resolve(in: [opened])?.isSensitive == true)

        // A read that began before the change brings the older copy.
        try await store.delete(id: opened.id)
        try await store.insert(opened, content: .text("synthetic value"))
        #expect(await session.refresh(from: store))
        #expect(session.item?.isSensitive == true)

        try await store.delete(id: opened.id)
        #expect(await !session.refresh(from: store))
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
