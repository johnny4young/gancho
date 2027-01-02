import Foundation
import GanchoKit
import Testing

@testable import GanchoAppCore

/// A clip inside its undo window is still stored. These are the actions that
/// must not wait for its timer: taking its free slot, and quitting.
@Suite("Pending deletes — free slots and quitting", .timeLimit(.minutes(1)))
@MainActor
struct PendingDeletionEdgesTests {
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("pending-deletion-edges-\(UUID())")
    private let curation = ClipCurationController()

    private func save(_ text: String, in store: GRDBClipboardStore) async throws -> ClipItem {
        try await store.insert(ClipItem(preview: text, contentHash: text), content: .text(text))
    }

    private func beginDeletion(
        of items: [ClipItem], in store: GRDBClipboardStore, with deletions: DeletionCoordinator
    ) {
        deletions.beginDeletion(
            items.map(\.id),
            performDelete: { ids in for id in ids { try? await store.delete(id: id) } },
            didFinish: { _ in })
    }

    private func fillSlots(
        _ slot: DeletionCoordinator.FreeSlot, in store: GRDBClipboardStore
    ) async throws -> ClipItem {
        let limit = slot == .pin ? PinLimits.freeMaxPins : SnippetLimits.freeMaxSnippets
        var last = ClipItem(preview: "")
        for index in 0..<limit {
            last = try await save("holder \(index)", in: store)
            switch slot {
            case .pin: try await store.setPinned(id: last.id, true)
            case .snippet: try await store.promoteToSnippet(id: last.id, title: nil)
            }
        }
        return last
    }

    @Test("A pinned clip waiting for Undo gives up its free slot")
    func pinTakesAPendingSlot() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GRDBClipboardStore(directory: root)
        let deletions = DeletionCoordinator(grace: .seconds(600))
        let holder = try await fillSlots(.pin, in: store)
        let new = try await save("new", in: store)
        func pin() async -> ClipCurationController.PinOutcome {
            await curation.togglePin(
                new, tier: .free, store: store, engine: NoopSyncEngine(), deletions: deletions)
        }

        let unrelated = try await save("unrelated", in: store)
        beginDeletion(of: [unrelated], in: store, with: deletions)
        #expect(await pin() == .freeLimitReached)
        #expect(deletions.isPending(unrelated.id), "no slot to free, so Undo stays open")

        beginDeletion(of: [holder], in: store, with: deletions)
        #expect(await pin() == .pinned)
        #expect(!deletions.hasPending)
    }

    @Test("A snippet waiting for Undo gives up its free slot", arguments: [true, false])
    func snippetTakesAPendingSlot(promoting: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GRDBClipboardStore(directory: root)
        let deletions = DeletionCoordinator(grace: .seconds(600))
        let holder = try await fillSlots(.snippet, in: store)
        let new = try await save("new", in: store)
        func add() async throws {
            if promoting {
                let outcome = await curation.promoteToSnippet(
                    new, tier: .free, store: store, deletions: deletions)
                if outcome == .freeLimitReached { throw SnippetDraftSaveError.freeLimitReached }
            } else {
                _ = try await deletions.savingSnippet(in: store) {
                    try await SnippetDraftController().saveRecovered(
                        item: ClipItem(preview: "draft"), text: "draft", keyword: nil, isPro: false,
                        store: store, engine: NoopSyncEngine())
                }
            }
        }

        await #expect(throws: SnippetDraftSaveError.freeLimitReached) { try await add() }
        beginDeletion(of: [holder], in: store, with: deletions)
        try await add()

        #expect(try await store.item(id: holder.id) == nil)
        #expect(try await store.snippetCount() == SnippetLimits.freeMaxSnippets)
    }

    private func withJournal(
        _ body: @MainActor (PendingDeletionJournal) async throws -> Void
    ) async throws {
        let suite = "pending-deletion-edges-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try await body(PendingDeletionJournal(defaults: defaults))
    }

    @Test("Quitting deletes what waits for Undo without the main actor, and leaves a tombstone")
    func quittingCommits() async throws {
        try await withJournal { journal in
            let store = try GRDBClipboardStore(directory: root)
            let deletions = DeletionCoordinator(grace: .seconds(600), journal: journal)
            let item = try await save("gone", in: store)
            beginDeletion(of: [item], in: store, with: deletions)

            deletions.commitPendingBeforeExit(upTo: .seconds(30)) { ids, cutoffs in
                await ClipDeletionWorkflow().delete(
                    ids: ids, store: store, syncStore: store, engine: NoopSyncEngine(),
                    syncEnabled: true, cutoffs: cutoffs
                ).failedIDs(of: ids)
            }

            #expect(try await store.item(id: item.id) == nil)
            #expect(try await store.pendingDeletionRecordIDs().contains(item.id.uuidString))
            #expect(journal.load().isEmpty)
        }
    }

    @Test("A delete that fails or is too slow while quitting waits for the next launch")
    func quittingLeavesTheRestInTheJournal() async throws {
        try await withJournal { journal in
            let deletions = DeletionCoordinator(grace: .seconds(600), journal: journal)
            let item = UUID()
            deletions.beginDeletion([item], performDelete: { _ in }, didFinish: { _ in })

            deletions.commitPendingBeforeExit(upTo: .seconds(30)) { ids, _ in Set(ids) }
            #expect(Set(journal.load().keys) == [item], "it failed")

            deletions.commitPendingBeforeExit(upTo: .milliseconds(20)) { _, _ in
                try? await Task.sleep(for: .seconds(1))
                return []
            }
            #expect(Set(journal.load().keys) == [item], "it did not finish in time")
        }
    }
}

/// The Mac shell can't run here, so this pins where it must settle or leave out
/// clips that wait for Undo.
@Suite("Pending deletes — what the Mac shell has to do")
struct MacPendingDeletionShellTests {
    /// The shell's source from `start` up to `end`.
    private func excerpt(_ file: String, from start: String, to end: String) throws -> Substring {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let source = try String(
            contentsOf: root.appendingPathComponent("Apps/GanchoMac/\(file)"), encoding: .utf8)
        let from = try #require(source.range(of: start), "\(file): \(start)")
        let rest = source[from.upperBound...]
        let to = try #require(rest.range(of: end), "\(file): \(end)")
        return rest[..<to.lowerBound]
    }

    @Test(
        "Backup, Ask, restore, launch and quit account for pending deletes",
        arguments: [
            (
                "GeneralSettingsTab.swift", "func backupHistory()", "GanchoArchive.export(",
                "deletions.commitPending()"
            ),
            (
                "AppModel.swift", "intelligenceFacade.ask(", "case .unavailable:",
                "excluding: pendingDeletionIDs"
            ),
            (
                "AppModel+BackupRestore.swift", "func withRestorePolicy<T>(", "restoreQueue.run",
                "deletions.commitPending()"
            ),
            (
                "AppModel+BackupRestore.swift", "func planningRestore<T>(", "restoreQueue.run",
                "deletions.commitPending()"
            ),
            (
                "AppModel.swift", "let deletions = DeletionCoordinator(", "self.deletions",
                "PendingDeletionJournal("
            ),
            (
                "AppModel.swift", "self?.applyTier(tier)", "configureSync()",
                "await finishInterruptedDeletions()"
            ),
            (
                "AppModel.swift", "func commitDeletionsBeforeQuitting()", "return failed",
                "spotlight.remove("
            ),
            (
                "GanchoMacApp.swift", "func applicationWillTerminate(", "stopStoreKeyBroker()",
                "commitDeletionsBeforeQuitting()"
            )
        ])
    func settlesPendingDeletes(file: String, start: String, end: String, call: String) throws {
        #expect(try excerpt(file, from: start, to: end).contains(call))
    }
}
