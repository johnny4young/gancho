import Foundation
import Testing

@testable import GanchoAppCore

/// Ordered event log for the coordinator's two commit hooks, so a test asserts
/// not just that they ran but in what ORDER and how many times — the gate that
/// keeps the remove-before-didFinish contract non-vacuous. `@MainActor` because
/// the coordinator invokes its hooks on the main actor and the suite is too, so
/// no cross-actor hop is needed to read the log back.
@MainActor
private final class Recorder {
    private(set) var log: [String] = []

    func record(_ entry: String) { log.append(entry) }

    var performCount: Int { log.filter { $0.hasPrefix("perform") }.count }
    var finishCount: Int { log.filter { $0.hasPrefix("finish") }.count }
}

// Drives the undo-window deletion state machine deterministically: the grace is
// injected small so the commit fires promptly, and every wait is a BOUNDED poll
// on the observable state (never a fixed sleep sized to the grace, which would
// flake). The commit hooks are recorded so the tests pin ordering and counts,
// not merely "something happened".
// Serialized: these tests each spin an unstructured main-actor timer task, and
// under Swift Testing's default parallelism a post-`sleep` continuation can be
// starved past a poll window on a loaded CI runner. Serializing removes the
// intra-suite contention so the commit lands deterministically.
@Suite("Deletion coordinator — undo-window state machine", .serialized)
@MainActor
struct DeletionCoordinatorTests {
    /// Polls `condition` on the main actor until it holds or the deadline passes.
    /// Deterministic without a fixed grace-sized sleep: the loop simply observes
    /// the state the coordinator's async commit mutates, so it returns the moment
    /// the commit lands rather than after a guessed delay.
    private func waitUntil(
        _ condition: @MainActor () -> Bool,
        timeout: Duration = .seconds(30)
    ) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    @Test("beginDeletion marks the id pending immediately")
    func beginMarksPending() {
        let coordinator = DeletionCoordinator(grace: .seconds(60))
        let id = UUID()

        coordinator.beginDeletion(id, performDelete: { _ in }, didFinish: { _ in })

        #expect(coordinator.isPending(id))
        #expect(coordinator.hasPending)
    }

    @Test("pendingIDs moves on every entry and exit, where hasPending cannot")
    func pendingIDsTracksEachTransition() {
        // A cached list is rebuilt off a CHANGE in this value, so it has to
        // differ across a second delete arriving mid-window and across an undo
        // that leaves another clip pending. `hasPending` is `true` through all
        // of that, which is exactly why it cannot drive the rebuild.
        let coordinator = DeletionCoordinator(grace: .seconds(60))
        let first = UUID()
        let second = UUID()
        #expect(coordinator.pendingIDs.isEmpty)

        let firstTransaction = coordinator.beginDeletion(
            first, performDelete: { _ in }, didFinish: { _ in })
        #expect(coordinator.pendingIDs == [first])

        let secondTransaction = coordinator.beginDeletion(
            second, performDelete: { _ in }, didFinish: { _ in })
        #expect(coordinator.pendingIDs == [first, second])
        #expect(coordinator.hasPending)

        coordinator.undo(secondTransaction, then: { _ in })
        #expect(coordinator.pendingIDs == [first])
        // Still true — the signal a view could NOT have keyed on.
        #expect(coordinator.hasPending)

        coordinator.undo(firstTransaction, then: { _ in })
        #expect(coordinator.pendingIDs.isEmpty)
    }

    @Test("After the grace: performDelete runs once THEN didFinish, and clears pending")
    func commitRunsInOrderAndClearsPending() async {
        // Zero grace: the commit becomes ready on the next executor turn instead
        // of after a wall-clock window that can be starved under load, so the poll
        // observes it deterministically. The ordering assertions are the point.
        let coordinator = DeletionCoordinator(grace: .zero)
        let recorder = Recorder()
        let id = UUID()

        coordinator.beginDeletion(
            id,
            performDelete: { _ in recorder.record("perform") },
            // Capture the pending state AT the didFinish call so the test proves
            // the remove happened BEFORE didFinish (a failed store delete relies
            // on the list re-deriving from the store with the hold already gone).
            // Weak to avoid a coordinator→task→closure→coordinator retain cycle.
            didFinish: { [weak coordinator] _ in
                recorder.record("finish-pending=\(coordinator?.isPending(id) ?? true)")
            })

        #expect(coordinator.isPending(id))

        await waitUntil({ recorder.finishCount == 1 }, timeout: .seconds(5))

        #expect(recorder.log == ["perform", "finish-pending=false"])
        #expect(recorder.performCount == 1)
        #expect(recorder.finishCount == 1)
        #expect(!coordinator.isPending(id))
        #expect(!coordinator.hasPending)
    }

    @Test("undo before the grace: performDelete never runs and pending clears")
    func undoBeforeGraceCancelsCommit() async {
        let coordinator = DeletionCoordinator(grace: .milliseconds(50))
        let recorder = Recorder()
        let id = UUID()

        coordinator.beginDeletion(
            id,
            performDelete: { _ in recorder.record("perform") },
            didFinish: { _ in recorder.record("finish") })
        #expect(coordinator.isPending(id))

        coordinator.undo(id) { _ in recorder.record("undo-then") }

        // The hold is cleared synchronously by undo; the `then` refresh is async.
        #expect(!coordinator.isPending(id))
        await waitUntil { recorder.log.contains("undo-then") }

        // Wait past the original window to prove the cancelled timer never fires.
        await waitUntil({ false }, timeout: .milliseconds(150))

        #expect(recorder.performCount == 0)
        #expect(recorder.finishCount == 0)
        #expect(recorder.log == ["undo-then"])
        #expect(!coordinator.isPending(id))
    }

    @Test("A second beginDeletion for the same id cancels the first timer — one commit")
    func repeatedBeginCommitsOnce() async {
        let coordinator = DeletionCoordinator(grace: .milliseconds(30))
        let recorder = Recorder()
        let id = UUID()

        coordinator.beginDeletion(
            id,
            performDelete: { _ in recorder.record("perform-first") },
            didFinish: { _ in recorder.record("finish-first") })
        // Restart the window before the first timer could fire; its task must be
        // cancelled so only the second commit ever runs.
        coordinator.beginDeletion(
            id,
            performDelete: { _ in recorder.record("perform-second") },
            didFinish: { _ in recorder.record("finish-second") })

        #expect(coordinator.isPending(id))

        await waitUntil { recorder.finishCount == 1 }
        // Give any erroneously-live first timer ample time to also fire.
        await waitUntil({ false }, timeout: .milliseconds(120))

        #expect(recorder.performCount == 1)
        #expect(recorder.finishCount == 1)
        #expect(recorder.log == ["perform-second", "finish-second"])
        #expect(!coordinator.isPending(id))
    }

    @Test("A batch owns one timer and one Undo transaction")
    func batchUndoIsAtomic() async {
        let coordinator = DeletionCoordinator(grace: .milliseconds(50))
        let ids = [UUID(), UUID(), UUID()]
        var log: [String] = []

        let transaction = coordinator.beginDeletion(
            ids,
            performDelete: { received in log.append("perform:\(received.count)") },
            didFinish: { received in log.append("finish:\(received.count)") })

        #expect(transaction.clipIDs == ids)
        #expect(ids.allSatisfy(coordinator.isPending))

        coordinator.undo(transaction) { received in
            log.append("undo:\(received.count)")
        }

        #expect(ids.allSatisfy { !coordinator.isPending($0) })
        await waitUntil { log == ["undo:3"] }
        await waitUntil({ false }, timeout: .milliseconds(150))

        #expect(log == ["undo:3"])
        #expect(!coordinator.hasPending)
    }

    @Test("A batch commits in visible order and clears every pending id before finish")
    func batchCommitRunsOnce() async {
        let coordinator = DeletionCoordinator(grace: .zero)
        let ids = [UUID(), UUID(), UUID()]
        var performed: [[UUID]] = []
        var finished: [[UUID]] = []
        var pendingAtFinish = true

        coordinator.beginDeletion(
            ids,
            performDelete: { performed.append($0) },
            didFinish: { received in
                finished.append(received)
                pendingAtFinish = ids.contains(where: coordinator.isPending)
            })

        await waitUntil { finished.count == 1 }

        #expect(performed == [ids])
        #expect(finished == [ids])
        #expect(!pendingAtFinish)
        #expect(!coordinator.hasPending)
    }

    @Test("commitPending runs every open window now, oldest first, and closes its undo")
    func commitPendingRunsOpenWindowsInOrder() async {
        let coordinator = DeletionCoordinator(grace: .seconds(60))
        let first = UUID()
        let second = UUID()
        var log: [String] = []

        let firstDelete = coordinator.beginDeletion(
            [first], performDelete: { _ in log.append("perform:first") },
            didFinish: { _ in log.append("finish:first") })
        coordinator.beginDeletion(
            [second], performDelete: { _ in log.append("perform:second") },
            didFinish: { _ in log.append("finish:second") })

        await coordinator.commitPending()

        #expect(log == ["perform:first", "finish:first", "perform:second", "finish:second"])
        #expect(!coordinator.hasPending)

        coordinator.undo(firstDelete) { _ in log.append("undo") }
        await coordinator.commitPending()
        #expect(log.count == 4, "a committed delete can be neither undone nor run twice")
    }

    @Test("commitPending leaves an undone delete alone")
    func commitPendingSkipsUndoneDeletes() async {
        let coordinator = DeletionCoordinator(grace: .seconds(60))
        var performed = 0
        var restored = false
        let transaction = coordinator.beginDeletion(
            [UUID()], performDelete: { _ in performed += 1 }, didFinish: { _ in })

        coordinator.undo(transaction) { _ in restored = true }
        await coordinator.commitPending()
        await waitUntil { restored }

        #expect(performed == 0)
        #expect(restored)
    }

    @Test("commitPending waits for a delete whose window had already closed")
    func commitPendingWaitsForADeleteInFlight() async {
        let coordinator = DeletionCoordinator(grace: .milliseconds(1))
        var started = false
        var finished = false
        var release: CheckedContinuation<Void, Never>?
        coordinator.beginDeletion(
            [UUID()],
            performDelete: { _ in
                await withCheckedContinuation {
                    release = $0
                    started = true
                }
            },
            didFinish: { _ in
                await Task.yield()
                finished = true
            })
        await waitUntil { started }

        Task { release?.resume() }
        await coordinator.commitPending()

        #expect(finished)
    }

    @Test("The next launch finishes a delete whose process died in its window")
    func interruptedDeletionsRunAtTheNextLaunch() async throws {
        let suite = "pending-deletions-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let journal = PendingDeletionJournal(defaults: defaults)
        let killed = DeletionCoordinator(grace: .seconds(60), journal: journal)
        let deleted = UUID()
        killed.beginDeletion([deleted], performDelete: { _ in }, didFinish: { _ in })
        let undone = killed.beginDeletion([UUID()], performDelete: { _ in }, didFinish: { _ in })
        killed.undo(undone) { _ in }
        let began = try #require(killed.cutoffs[deleted])

        let relaunched = DeletionCoordinator(grace: .seconds(60), journal: journal)
        var performed: [UUID] = []
        var cutoff: Date?
        #expect(relaunched.pendingIDs == [deleted], "hidden from the first list on")
        for _ in 0..<2 {
            await relaunched.commitInterrupted(
                performDelete: { ids in
                    performed += ids
                    cutoff = relaunched.cutoffs[deleted]
                }, didFinish: { _ in })
        }

        #expect(performed == [deleted], "only the open delete runs, and only once")
        #expect(cutoff == began, "a save made since the delete began still keeps the clip")
    }

    @Test("An interrupted delete waits for its store, and is tried there only once")
    func interruptedDeletionsAreTriedOnce() async throws {
        let suite = "pending-deletions-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let journal = PendingDeletionJournal(defaults: defaults)
        let old = UUID()
        DeletionCoordinator(grace: .seconds(60), journal: journal)
            .beginDeletion([old], performDelete: { _ in }, didFinish: { _ in })

        // A launch on the in-memory fallback never gets to the old delete.
        let fallback = DeletionCoordinator(grace: .seconds(60), journal: journal)
        fallback.beginDeletion([UUID()], performDelete: { _ in }, didFinish: { _ in })
        await fallback.commitPending()
        fallback.beginDeletion([UUID()], performDelete: { _ in }, didFinish: { _ in })
        fallback.commitPendingBeforeExit(upTo: .seconds(30)) { _, _ in [] }
        #expect(Set(journal.load().keys) == [old], "a new delete must not drop the old one")

        // The next one reaches it, and its store fails.
        let failing = DeletionCoordinator(grace: .seconds(60), journal: journal)
        var hiddenDuringDelete = false
        var shownAfter = false
        await failing.commitInterrupted(
            performDelete: { _ in hiddenDuringDelete = failing.isPending(old) },
            didFinish: { _ in shownAfter = !failing.isPending(old) })
        #expect(hiddenDuringDelete)
        #expect(shownAfter, "the clip is back, so the user can keep it")
        #expect(journal.load().isEmpty, "a later launch must not delete it")
        #expect(failing.cutoffs.isEmpty)
    }

    @Test("Cancelling whoever asked for the commit does not cancel the deletes")
    func cancelledCallerStillCommits() async {
        let coordinator = DeletionCoordinator(grace: .seconds(600))
        var wasCancelled: [Bool] = []
        for _ in 0..<2 {
            coordinator.beginDeletion(
                [UUID()], performDelete: { _ in wasCancelled.append(Task.isCancelled) },
                didFinish: { _ in wasCancelled.append(Task.isCancelled) })
        }
        let importer = Task { await coordinator.commitPending() }
        importer.cancel()
        await importer.value

        #expect(wasCancelled == [false, false, false, false])
    }

    @Test("Undo arriving while the delete is in flight is refused, not half-applied")
    func undoDuringDeleteIsRefused() async {
        let id = UUID()
        let coordinator = DeletionCoordinator(grace: .milliseconds(1))
        var deleteStarted = false
        var release: CheckedContinuation<Void, Never>?
        var finished = false
        var undone = false

        let transaction = coordinator.beginDeletion(
            [id],
            performDelete: { _ in
                deleteStarted = true
                await withCheckedContinuation { release = $0 }
            },
            didFinish: { _ in finished = true })
        await waitUntil { deleteStarted }

        coordinator.undo(transaction, then: { _ in undone = true })
        #expect(coordinator.isPending(id), "the row stays hidden until the delete lands")

        release?.resume()
        await waitUntil { finished }
        #expect(finished)
        #expect(!undone)
        #expect(!coordinator.hasPending)
    }

    /// `commitPending` closes the windows here, not a short timer: a timer could
    /// close the second one just before the undo, with its delete not started yet.
    @Test(
        "Starting another delete during an in-flight commit ignores the committing clip and keeps the new one pending",
        .timeLimit(.minutes(1)), arguments: [true, false])
    func beginDeletionDuringInFlightDeleteDoesNotClobberPending(undoesInTime: Bool) async {
        let first = UUID()
        let second = UUID()
        let coordinator = DeletionCoordinator(grace: .seconds(600))
        let firstDelete = SearchGate()
        let secondDelete = SearchGate()
        var finished: [UUID] = []
        var undone = false

        coordinator.beginDeletion(
            [first], performDelete: { _ in await firstDelete.hold() },
            didFinish: { finished += $0 })
        let firstCommit = Task { await coordinator.commitPending() }
        #expect(await firstDelete.waitUntilEntered())

        let duplicate = coordinator.beginDeletion(
            [first], performDelete: { _ in }, didFinish: { _ in })
        #expect(duplicate.clipIDs.isEmpty)

        let overlapping = coordinator.beginDeletion(
            [first, second], performDelete: { _ in await secondDelete.hold() },
            didFinish: { finished += $0 })
        #expect(overlapping.clipIDs == [second])
        #expect(coordinator.pendingIDs == [first, second])

        await firstDelete.release()
        await firstCommit.value
        #expect(finished == [first])
        #expect(coordinator.pendingIDs == [second])

        if undoesInTime {
            await withCheckedContinuation { restored in
                coordinator.undo(overlapping) { _ in
                    undone = true
                    restored.resume()
                }
                #expect(!coordinator.hasPending, "an accepted undo shows the clip at once")
            }
            await coordinator.commitPending()
        } else {
            let secondCommit = Task { await coordinator.commitPending() }
            #expect(await secondDelete.waitUntilEntered())
            coordinator.undo(overlapping) { _ in undone = true }
            #expect(coordinator.pendingIDs == [second], "too late: hidden until the delete lands")
            await secondDelete.release()
            await secondCommit.value
        }

        #expect(undone == undoesInTime)
        #expect(finished == (undoesInTime ? [first] : [first, second]))
        #expect(!coordinator.hasPending)
    }

    @Test("Folding several overlapping batches keeps a deterministic clip order")
    func foldingOverlappingBatchesIsDeterministic() async {
        // Two pending batches, then a third request that overlaps BOTH. The
        // folded order must be oldest-batch-first (one/two, then three/four,
        // then the new id) — never the Dictionary's unordered `values` order.
        let one = UUID()
        let two = UUID()
        let three = UUID()
        let four = UUID()
        let five = UUID()
        let coordinator = DeletionCoordinator(grace: .seconds(60))
        coordinator.beginDeletion([one, two], performDelete: { _ in }, didFinish: { _ in })
        coordinator.beginDeletion([three, four], performDelete: { _ in }, didFinish: { _ in })

        // Overlaps the first batch (one) and the second (four), and adds five.
        let folded = coordinator.beginDeletion(
            [one, four, five], performDelete: { _ in }, didFinish: { _ in })

        #expect(folded.clipIDs == [one, two, three, four, five])
        #expect([one, two, three, four, five].allSatisfy(coordinator.isPending))
    }
}
