import ClipboardCore
import CryptoKit
import Foundation
import GanchoKit
import Testing

@testable import GanchoAppCore

/// Records what the service asked the system index to do.
private actor FakeIndex: SpotlightIndexing {
    private(set) var replaced: [[SpotlightEntry]] = []
    private(set) var removeAllCalls = 0

    func replaceAll(with entries: [SpotlightEntry]) async throws { replaced.append(entries) }
    func remove(_ ids: [UUID]) async throws {}
    func removeAll() async throws { removeAllCalls += 1 }
}

/// A system index whose every write fails — the runner-denied/error case.
private struct BrokenIndex: SpotlightIndexing {
    struct Failure: Error {}
    func replaceAll(with entries: [SpotlightEntry]) async throws { throw Failure() }
    func remove(_ ids: [UUID]) async throws { throw Failure() }
    func removeAll() async throws { throw Failure() }
}

/// A system index that does not answer until released.
private actor HangingIndex: SpotlightIndexing {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var entered = false

    func replaceAll(with entries: [SpotlightEntry]) async throws { await hang() }
    func remove(_ ids: [UUID]) async throws { await hang() }
    func removeAll() async throws { await hang() }
    private func hang() async {
        entered = true
        await withCheckedContinuation { waiting.append($0) }
    }
    func release() {
        for continuation in waiting { continuation.resume() }
        waiting = []
    }
}

/// Shows what it was last given. One write can fail or wait.
private actor ScriptedIndex: SpotlightIndexing {
    struct Failure: Error {}
    private var entries: [UUID: String] = [:]
    var titles: Set<String> { Set(entries.values) }
    private(set) var writes = 0
    private var failsNext = false
    private var holdNext: SearchGate?

    func failNext() { failsNext = true }
    func holdNext(_ gate: SearchGate) { holdNext = gate }

    func replaceAll(with entries: [SpotlightEntry]) async throws {
        writes += 1
        self.entries = [:]
        if failsNext {
            failsNext = false
            throw Failure()
        }
        await holdIfAsked()
        for entry in entries { self.entries[entry.id] = entry.title }
    }
    func removeAll() async throws {
        await holdIfAsked()
        entries = [:]
    }
    func remove(_ ids: [UUID]) async throws {
        for id in ids { entries[id] = nil }
    }
    private func holdIfAsked() async {
        guard let gate = holdNext else { return }
        holdNext = nil
        await gate.hold()
    }
}

/// Minimal curated-store fake: `snippets()` plus a scripted browse order.
private actor FakeCuratedStore: ClipReading, SnippetStoring {
    struct ReadFailure: Error {}
    var snippetItems: [ClipItem] = []
    var browse: [ClipItem] = []
    private let texts: [UUID: String]
    private let contentFailure: (any Error)?
    private let failsSnippets: Bool
    private let failsBrowse: Bool

    init(
        snippets: [ClipItem], browse: [ClipItem], texts: [UUID: String] = [:],
        contentFailure: (any Error)? = nil,
        failsSnippets: Bool = false, failsBrowse: Bool = false
    ) {
        self.texts = texts
        self.contentFailure = contentFailure
        snippetItems = snippets
        self.browse = browse
        self.failsSnippets = failsSnippets
        self.failsBrowse = failsBrowse
    }

    func setSnippets(_ items: [ClipItem]) { snippetItems = items }

    func snippets() async throws -> [ClipItem] {
        if failsSnippets { throw ReadFailure() }
        return snippetItems
    }
    func recentForBrowse(offset: Int, limit: Int) async throws -> [ClipItem] {
        if failsBrowse { throw ReadFailure() }
        return Array(browse.dropFirst(offset).prefix(limit))
    }

    // ClipReading surface the service never touches.
    func items(offset: Int, limit: Int) async throws -> [ClipItem] { [] }
    func items(ids: [UUID]) async throws -> [ClipItem] { [] }
    func item(id: UUID) async throws -> ClipItem? { nil }
    func content(for id: UUID) async throws -> ClipContent? {
        if let contentFailure { throw contentFailure }
        return texts[id].map(ClipContent.text)
    }
    func count() async throws -> Int { 0 }
    func thumbnailData(for id: UUID) async throws -> Data? { nil }

    // SnippetStoring surface the service never touches.
    func promoteToSnippet(id: UUID, title: String?) async throws {}
    func demoteFromSnippet(id: UUID) async throws {}
    func snippetCount() async throws -> Int { snippetItems.count }
    func saveSnippet(title: String, text: String, language: String?) async throws -> ClipItem {
        ClipItem(preview: text)
    }
    func updateSnippet(id: UUID, title: String, text: String) async throws {}
    func setKeyword(id: UUID, keyword: String?) async throws {}
    func incrementUses(id: UUID) async throws {}
    func snippet(matchingKeyword keyword: String) async throws -> ClipItem? { nil }
}

@Suite("Library Spotlight — curated-only donation")
struct LibrarySpotlightServiceTests {
    @Test("A background run that expires stops waiting for an index that hangs")
    @MainActor
    func cancelledWaitLeavesAHangingIndex() async {
        let index = HangingIndex()
        let store = FakeCuratedStore(snippets: [], browse: [])
        let update = Task<Void, Never> {
            await LibrarySpotlightService(index: index).reconcile(store: store, enabled: false)
        }
        var returned = false
        let background = Task {
            await update.valueUnlessCancelled()
            returned = true
        }
        while await !index.entered { await Task.yield() }
        #expect(!returned)

        background.cancel()
        for _ in 0..<2_000 where !returned { try? await Task.sleep(for: .milliseconds(1)) }

        #expect(returned, "the run must still reach its cleanup")
        await index.release()
        await update.valueUnlessCancelled()
    }

    private func clip(
        _ preview: String, title: String = "", pinned: Bool = false,
        sensitive: Bool = false, kind: ClipContentKind = .text, expires: Date? = nil
    ) -> ClipItem {
        ClipItem(
            kind: kind, title: title, preview: preview, contentHash: preview,
            isPinned: pinned, isSensitive: sensitive, expiresAt: expires)
    }

    @Test("Unsafe items never map to an entry: sensitive, expiring, masked kinds")
    func safetyBoundary() {
        #expect(LibrarySpotlightService.entry(for: clip("safe note")) != nil)
        #expect(LibrarySpotlightService.entry(for: clip("s", sensitive: true)) == nil)
        #expect(
            LibrarySpotlightService.entry(for: clip("e", expires: .now + 60)) == nil)
        #expect(LibrarySpotlightService.entry(for: clip("x", kind: .secret)) == nil)
        #expect(LibrarySpotlightService.entry(for: clip("x", kind: .jwt)) == nil)
        #expect(LibrarySpotlightService.entry(for: clip("x", kind: .creditCard)) == nil)
        #expect(LibrarySpotlightService.entry(for: clip("")) == nil, "no title, no entry")
    }

    @Test("Entries carry the title (or first preview line) — never full content")
    func entryShape() throws {
        let titled = try #require(
            LibrarySpotlightService.entry(for: clip("body text", title: "My snippet")))
        #expect(titled.title == "My snippet")

        let untitled = try #require(
            LibrarySpotlightService.entry(for: clip("first line\nsecond line")))
        #expect(untitled.title == "first line")
        #expect(untitled.summary == "first line\nsecond line")
    }

    @Test("Secret-shaped spans inside an ordinary curated clip never reach the donation")
    func entryRedactsSecretSpans() throws {
        let memo = clip(
            "deploy notes: staging key sk-live-gancho-4242424242 rotates Friday",
            title: "Deploy sk-live-gancho-4242424242", pinned: true)
        let entry = try #require(LibrarySpotlightService.entry(for: memo))
        #expect(!entry.title.contains("sk-live-gancho-4242424242"))
        #expect(!entry.summary.contains("sk-live-gancho-4242424242"))
        #expect(entry.summary.contains("[redacted]"))
    }

    @Test("A secret the preview cuts short is recognized in the full text")
    func cutSecretsNeverReachTheDonation() async throws {
        let lead = String(repeating: "a ", count: 50)
        let token = lead + "ghp" + "_" + String(repeating: "fake", count: 10)
        let pgp =
            "-----BEGIN PGP PRIVATE KEY" + " BLOCK-----\n" + String(repeating: "fake", count: 50)
        let clips = [token, pgp].map { clip(String($0.prefix(120)), title: "Note", pinned: true) }
        let unreadable = clip(String(token.prefix(120)) + " ", title: "Gone", pinned: true)
        let index = FakeIndex()
        let store = FakeCuratedStore(
            snippets: [], browse: clips + [unreadable],
            texts: [clips[0].id: token, clips[1].id: pgp])
        #expect(await LibrarySpotlightService(index: index).reconcile(store: store, enabled: true))
        let entries = try #require(await index.replaced.first)
        #expect(entries.map(\.summary) == [lead + "[redacted]", "[redacted]"])
    }

    @Test("A failed text read leaves the index alone; a clip sealed under a lost key is skipped")
    func contentReadFailures() async throws {
        let long = clip(String(repeating: "a ", count: 60), title: "Long", pinned: true)
        let short = clip("short", title: "Short", pinned: true)
        func titles(failure: any Error) async -> [[String]] {
            let index = FakeIndex()
            let store = FakeCuratedStore(
                snippets: [], browse: [long, short], contentFailure: failure)
            await LibrarySpotlightService(index: index).reconcile(store: store, enabled: true)
            return await index.replaced.map { $0.map(\.title) }
        }
        #expect(await titles(failure: FakeCuratedStore.ReadFailure()).isEmpty)
        #expect(await titles(failure: CryptoKitError.authenticationFailure) == [["Short"]])
    }

    @Test("A cut preview that differs from the text never falls back to the cut")
    func cutPreviewIsNeverTrusted() throws {
        let token = "ghp" + "_" + String(repeating: "fake", count: 10)
        let lead = String(repeating: "a ", count: 50)
        let cut = String((lead + token).prefix(120))
        #expect(LibrarySpotlightService.entry(for: clip(cut, title: "Note")) == nil)
        let edited = try #require(
            LibrarySpotlightService.entry(for: clip(cut, title: "Note"), text: "b " + lead + token))
        #expect(edited.summary == "b " + lead + "[redacted]")
        // A file list is a label, not a cut of a text, so it needs none.
        let files = String(repeating: "report.pdf, ", count: 12)
        #expect(
            LibrarySpotlightService.entry(for: clip(files, kind: .fileReference))?.summary == files)
        // A generated title may hold half a secret that the preview holds whole.
        let short = "deploy with " + token
        let stored = "deploy with " + String(token.prefix(36)) + "…"
        #expect(
            LibrarySpotlightService.entry(for: clip(short, title: stored))?.title
                == "deploy with [redacted]")
    }

    @Test("Reconcile donates snippets plus the pinned browse prefix, de-duplicated")
    func reconcileComposesTheCuratedSet() async {
        var snippet = clip("deploy checklist", title: "Deploy")
        let pinnedSnippet = clip("shared", title: "Both", pinned: true)
        let pinnedOnly = clip("pinned note", pinned: true)
        let rawHistory = clip("raw history row")
        snippet.uses = 3

        let store = FakeCuratedStore(
            snippets: [snippet, pinnedSnippet],
            browse: [pinnedSnippet, pinnedOnly, rawHistory, clip("more raw")])
        let index = FakeIndex()
        await LibrarySpotlightService(index: index).reconcile(store: store, enabled: true)

        let donated = await index.replaced
        #expect(donated.count == 1)
        let ids = Set(donated[0].map(\.id))
        #expect(ids == Set([snippet.id, pinnedSnippet.id, pinnedOnly.id]))
        #expect(
            !donated[0].contains { $0.id == rawHistory.id },
            "raw history must never be donated")
    }

    @Test(
        "A library that cannot be read leaves the index untouched",
        arguments: [true, false])
    func failedReadKeepsTheIndex(snippetsFail: Bool) async {
        let index = FakeIndex()
        let store = FakeCuratedStore(
            snippets: [clip("kept")], browse: [clip("pinned", pinned: true)],
            failsSnippets: snippetsFail, failsBrowse: !snippetsFail)

        let reconciled = await LibrarySpotlightService(index: index)
            .reconcile(store: store, enabled: true)

        #expect(!reconciled)
        #expect(await index.replaced.isEmpty, "an unreadable library is not an empty one")
        #expect(await index.removeAllCalls == 0)
    }

    @Test("Saving and uploading an ordinary clip never rewrites the index")
    func unchangedSetIsNotWrittenAgain() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("spotlight-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try GRDBClipboardStore(directory: directory)
        let pinned = try await store.insert(
            clip("pinned", title: "Pinned"), content: .text("pinned"))
        try await store.setPinned(id: pinned.id, true)
        let index = ScriptedIndex()
        let service = LibrarySpotlightService(index: index)
        #expect(await service.reconcile(store: store, enabled: true))
        #expect(await index.writes == 1)

        let plain = try await store.insert(clip("plain", title: "Plain"), content: .text("plain"))
        // Sync reports a fetch and a send, each of which asks for a pass.
        for _ in 0..<2 { #expect(await service.reconcile(store: store, enabled: true)) }
        #expect(await index.writes == 1)

        try await store.setPinned(id: plain.id, true)
        #expect(await service.reconcile(store: store, enabled: true))
        #expect(await index.titles == ["Pinned", "Plain"], "a real change still writes")
    }

    enum Loss: CaseIterable { case failedWrite, turnedOff }

    @Test("The same set is written again once the index may have lost it", arguments: Loss.allCases)
    func lostSetIsWrittenAgain(_ loss: Loss) async {
        let kept = clip("kept", title: "Kept")
        let store = FakeCuratedStore(snippets: [kept], browse: [])
        let index = ScriptedIndex()
        let service = LibrarySpotlightService(index: index)
        await service.reconcile(store: store, enabled: true)

        switch loss {
        case .failedWrite:
            await store.setSnippets([])
            await index.failNext()
            #expect(await !service.reconcile(store: store, enabled: true))
            await store.setSnippets([kept])
        case .turnedOff:
            await service.reconcile(store: store, enabled: false)
        }
        await service.reconcile(store: store, enabled: true)

        #expect(await index.titles == ["Kept"])
    }

    @Test(
        "A write that overlapped an abandoned one does not count as landed",
        arguments: [true, false])
    func overlappingWritesAreNotTrusted(abandonedLandsFirst: Bool) async {
        let store = FakeCuratedStore(
            snippets: [clip("kept", title: "Kept"), clip("gone", title: "Gone")], browse: [])
        let index = ScriptedIndex()
        let service = LibrarySpotlightService(index: index)
        let (oldGate, newGate) = (SearchGate(), SearchGate())
        await index.holdNext(oldGate)
        let old = Task { await service.reconcile(store: store, enabled: true) }
        #expect(await oldGate.waitUntilEntered())
        await store.setSnippets([clip("kept", title: "Kept")])
        await index.holdNext(newGate)
        let new = Task { await service.reconcile(store: store, enabled: true) }
        #expect(await newGate.waitUntilEntered())

        for (gate, pass) in abandonedLandsFirst
            ? [(oldGate, old), (newGate, new)] : [(newGate, new), (oldGate, old)]
        {
            await gate.release()
            _ = await pass.value
        }
        #expect(await index.titles == ["Kept", "Gone"], "the late write put the title back")
        await service.reconcile(store: store, enabled: true)

        #expect(await index.titles == ["Kept"])
    }

    @Test("A wipe that lands after Spotlight is back on is repaired")
    func lateWipeIsRepaired() async {
        let store = FakeCuratedStore(snippets: [clip("kept", title: "Kept")], browse: [])
        let index = ScriptedIndex()
        let service = LibrarySpotlightService(index: index)
        let gate = SearchGate()
        await index.holdNext(gate)
        let wipe = Task { await service.reconcile(store: store, enabled: false) }
        #expect(await gate.waitUntilEntered())
        await service.reconcile(store: store, enabled: true)
        await gate.release()
        _ = await wipe.value
        #expect(await index.titles.isEmpty)

        await service.reconcile(store: store, enabled: true)

        #expect(await index.titles == ["Kept"])
    }

    @Test("Quitting takes a deleted snippet out of the index without the main actor")
    @MainActor
    func quittingRemovesDeletedClips() async {
        let (kept, gone) = (clip("kept", title: "Kept"), clip("gone", title: "Gone"))
        let store = FakeCuratedStore(snippets: [kept, gone], browse: [])
        let index = ScriptedIndex()
        let service = LibrarySpotlightService(index: index)
        await service.reconcile(store: store, enabled: true)
        let deletions = DeletionCoordinator(grace: .seconds(600))
        deletions.beginDeletion([gone.id], performDelete: { _ in }, didFinish: { _ in })

        deletions.commitPendingBeforeExit(upTo: .seconds(30)) { ids, _ in
            await service.remove(ids)
            return []
        }

        #expect(await index.titles == ["Kept"])
        await service.reconcile(store: store, enabled: true)
        #expect(await index.titles == ["Kept", "Gone"], "a later pass still writes the whole set")
    }

    @Test("A sensitive pinned clip is dropped at the mapping layer")
    func sensitivePinnedNeverDonated() async {
        let sensitivePin = clip("secret-ish", pinned: true, sensitive: true)
        let store = FakeCuratedStore(snippets: [], browse: [sensitivePin, clip("raw")])
        let index = FakeIndex()
        await LibrarySpotlightService(index: index).reconcile(store: store, enabled: true)
        #expect(await index.replaced == [[]])
    }

    @Test("Disabling the toggle wipes the domain instead of donating")
    func disabledWipes() async {
        let store = FakeCuratedStore(snippets: [clip("s", title: "T")], browse: [])
        let index = FakeIndex()
        let landed = await LibrarySpotlightService(index: index)
            .reconcile(store: store, enabled: false)
        #expect(landed)
        #expect(await index.removeAllCalls == 1)
        #expect(await index.replaced.isEmpty, "nothing may be donated while disabled")
    }

    @Test("A failed system-index write is reported, not swallowed")
    func indexFailureSurfaces() async {
        let store = FakeCuratedStore(snippets: [clip("s", title: "T")], browse: [])
        let broken = BrokenIndex()
        let service = LibrarySpotlightService(index: broken)
        #expect(await service.reconcile(store: store, enabled: true) == false)
        #expect(await service.reconcile(store: store, enabled: false) == false)
    }

    @Test("Pinned collection pages across the boundary and stops at the first unpinned row")
    func pinnedPrefixPagination() async {
        // More pins than one page (50) proves the page walk; the unpinned tail
        // proves the stop condition.
        let pins = (0..<60).map { clip("pin \($0)", pinned: true) }
        let store = FakeCuratedStore(snippets: [], browse: pins + [clip("raw")])
        let index = FakeIndex()
        await LibrarySpotlightService(index: index).reconcile(store: store, enabled: true)
        let donated = await index.replaced
        #expect(donated.first?.count == 60)
    }
}
