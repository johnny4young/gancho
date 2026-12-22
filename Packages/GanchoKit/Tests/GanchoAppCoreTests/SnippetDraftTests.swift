import Foundation
import Testing

@testable import GanchoAppCore

@Suite("Snippet editor draft across store reloads")
struct SnippetDraftTests {
    private let first = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let second = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    private let stored = SnippetDraft.Fields(title: "Greeting", keyword: "hi", body: "Hello")

    @Test("Typed text survives a reload of the same snippet")
    func dirtyBodySurvivesReload() {
        var draft = SnippetDraft(snippetID: first, stored: stored)
        draft.edited.body = "Hello there"

        draft.reload(snippetID: first, stored: stored)

        #expect(draft.edited.body == "Hello there")
        #expect(draft.isDirty)
    }

    @Test("Fields the user has not touched follow the store")
    func untouchedFieldsFollowStore() {
        var draft = SnippetDraft(snippetID: first, stored: stored)
        draft.edited.body = "Hello there"
        var renamed = stored
        renamed.title = "Greeting (renamed elsewhere)"

        draft.reload(snippetID: first, stored: renamed)

        #expect(draft.edited.title == "Greeting (renamed elsewhere)")
        #expect(draft.edited.body == "Hello there")
        #expect(draft.stored == renamed)
    }

    @Test("A field edited back to its stored text follows the store like an untouched one")
    func restoredFieldFollowsStore() {
        var draft = SnippetDraft(snippetID: first, stored: stored)
        draft.edited.keyword = "hello"
        draft.edited.body = "Hello there"
        draft.edited.body = stored.body
        let incoming = SnippetDraft.Fields(title: "Greeting 2", keyword: "hi2", body: "Hello 2")

        draft.reload(snippetID: first, stored: incoming)

        #expect(draft.edited.keyword == "hello")
        #expect(draft.edited.body == "Hello 2")
        #expect(draft.edited.title == "Greeting 2")
    }

    @Test("Another snippet replaces the draft, edits and all")
    func otherSnippetReplaces() {
        var draft = SnippetDraft(snippetID: first, stored: stored)
        draft.edited.body = "Hello there"
        let other = SnippetDraft.Fields(title: "Sign-off", keyword: "bye", body: "Regards")

        draft.reload(snippetID: second, stored: other)

        #expect(draft.snippetID == second)
        #expect(draft.edited == other)
        #expect(!draft.isDirty)
    }

    @Test("A save settles the draft only for the snippet it was made on")
    func markSaved() {
        var draft = SnippetDraft(snippetID: first, stored: stored)
        draft.edited.body = "Hello there"

        draft.markSaved(snippetID: second, draft.edited)
        #expect(draft.isDirty)

        draft.markSaved(snippetID: first, draft.edited)
        #expect(!draft.isDirty)
        #expect(draft.stored.body == "Hello there")
    }

    @Test("An empty draft is never dirty")
    func emptyDraft() {
        #expect(!SnippetDraft().isDirty)
        #expect(SnippetDraft().snippetID == nil)
    }

    @Test("Removal keeps edits through late saves and stale reloads")
    func missingDraftStaysUnsettled() {
        var draft = SnippetDraft(snippetID: first, stored: stored)
        draft.edited = .init(title: "Edited", keyword: "new", body: "New body")
        let edited = draft.edited
        draft.markMissing(snippetID: second)
        #expect(!draft.isMissing)
        draft.markMissing(snippetID: first)
        draft.markSaved(snippetID: first, edited)
        draft.reload(snippetID: first, stored: stored)
        #expect(draft.edited == edited)
        #expect(draft.requiresRecovery)
        #expect(draft.stored == stored)
    }

    @Test("A clean missing draft needs no recovery; a new identity resets absence")
    func cleanMissingAndNewIdentity() {
        var draft = SnippetDraft(snippetID: first, stored: stored)
        draft.markMissing(snippetID: first)
        #expect(!draft.requiresRecovery)
        draft.reload(snippetID: second, stored: stored)
        #expect(!draft.isMissing)
        #expect(draft.snippetID == second)
    }

    @Test("isLiteralText participates in dirty tracking and survives reload when edited")
    func literalToggleTracksDirtyAndReloads() {
        var draft = SnippetDraft(snippetID: first, stored: stored)
        #expect(!draft.isDirty)
        draft.edited.isLiteralText = true
        #expect(draft.isDirty)

        var incoming = stored
        incoming.title = "Renamed"
        draft.reload(snippetID: first, stored: incoming)
        #expect(draft.edited.title == "Renamed")
        #expect(draft.edited.isLiteralText)

        // Untouched literal flag follows the store on reload.
        var clean = SnippetDraft(snippetID: first, stored: stored)
        incoming.isLiteralText = true
        clean.reload(snippetID: first, stored: incoming)
        #expect(clean.edited.isLiteralText)
        #expect(!clean.isDirty)
    }

    @Test("SnippetDraftSaveQueue coalesces rapid edit + toggle and never auto-retries failures")
    func saveQueueCoalescingAndFailureSuppression() {
        var queue = SnippetDraftSaveQueue()
        var draft = SnippetDraft(snippetID: first, stored: stored)
        draft.edited.body = "Updated body"

        // Save 1 starts.
        let startedFirst = queue.enqueue(isSaving: false, draft: draft)
        #expect(startedFirst)
        let save1Fields = draft.edited

        // While Save 1 is in flight, user toggles Literal text -> pendingSave is recorded.
        draft.edited.isLiteralText = true
        let startedWhileBusy = queue.enqueue(isSaving: true, draft: draft)
        #expect(!startedWhileBusy)
        #expect(queue.pendingSave)

        // Save 1 succeeds -> markSaved updates stored to save1Fields, still dirty on isLiteralText.
        draft.markSaved(snippetID: first, save1Fields)
        let needsFollowUp = queue.complete(succeeded: true, snippetID: first, draft: draft)
        #expect(needsFollowUp)
        #expect(!queue.pendingSave)

        // Save 2 starts; while in flight, another edit arrives, then Save 2 FAILS.
        let startedSecond = queue.enqueue(isSaving: false, draft: draft)
        #expect(startedSecond)
        draft.edited.title = "Another edit"
        let queuedDuringFailure = queue.enqueue(isSaving: true, draft: draft)
        #expect(!queuedDuringFailure)
        let retryAfterFailure = queue.complete(succeeded: false, snippetID: first, draft: draft)
        #expect(!retryAfterFailure, "failed save must not auto-retry")
        #expect(!queue.pendingSave)

        // Rapid toggle on -> off while Save 1 is in flight still coalesces after markSaved.
        var flipped = SnippetDraft(snippetID: first, stored: stored)
        flipped.edited.isLiteralText = true
        let startedFlip = queue.enqueue(isSaving: false, draft: flipped)
        #expect(startedFlip)
        let onFields = flipped.edited
        flipped.edited.isLiteralText = false
        let queuedFlipBack = queue.enqueue(isSaving: true, draft: flipped)
        #expect(!queuedFlipBack)
        flipped.markSaved(snippetID: first, onFields)
        let needsFlipFollowUp = queue.complete(succeeded: true, snippetID: first, draft: flipped)
        #expect(needsFlipFollowUp)
    }
}
