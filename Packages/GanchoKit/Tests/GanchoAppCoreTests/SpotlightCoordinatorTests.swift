import Foundation
import Testing

@testable import GanchoAppCore

/// The library, its toggle and what Spotlight shows, with passes that can hang.
@MainActor
private final class FakeLibrary {
    var isEnabled = true
    var snippets = ["Kept", "Gone"]
    var indexed = ["Kept", "Gone"]
    var holdNextPass: SearchGate?
    var passTime: Duration = .zero
    private(set) var started = 0
    private(set) var finished = 0

    /// Reads the state first and writes last, like the real reconcile.
    func reconcile() async -> Bool? {
        started += 1
        let donated = isEnabled ? snippets : []
        if let gate = holdNextPass {
            holdNextPass = nil
            await gate.hold()
        }
        if passTime > .zero { try? await Task.sleep(for: passTime) }
        indexed = donated
        finished += 1
        return true
    }
}

@MainActor
@Suite("SpotlightCoordinator — reconcile policy and failure routing", .timeLimit(.minutes(1)))
struct SpotlightCoordinatorTests {
    /// Curation and clip changes stale the donated set; a board-only burst
    /// does not. This predicate is the whole "react to the right mutations"
    /// rule, so it is the thing worth pinning.
    @Test("Reacts to curation and clips, ignores board-only and capture-only bursts")
    func reactsToTheRightChanges() {
        #expect(SpotlightCoordinator.reactsTo([.curation]))
        #expect(SpotlightCoordinator.reactsTo([.clips]))
        #expect(SpotlightCoordinator.reactsTo([.boards, .curation]))
        #expect(SpotlightCoordinator.reactsTo([.clips, .boards]))
        #expect(!SpotlightCoordinator.reactsTo([.boards]))
        #expect(!SpotlightCoordinator.reactsTo([.captured]))
        #expect(!SpotlightCoordinator.reactsTo([.captured, .boards]))
        #expect(SpotlightCoordinator.reactsTo([.captured, .curation]))
        #expect(!SpotlightCoordinator.reactsTo([]))
    }

    @Test("A landed reconcile records no failure")
    func landedReconcileIsQuiet() async {
        var failures = 0
        let coordinator = SpotlightCoordinator(
            coalescer: SpotlightCoordinator.defaultCoalescer,
            reconcile: { true }, onFailure: { failures += 1 })
        await coordinator.reconcileNow()
        #expect(failures == 0)
    }

    @Test("A failed index write is routed to onFailure")
    func failedReconcileIsReported() async {
        var failures = 0
        let coordinator = SpotlightCoordinator(
            coalescer: SpotlightCoordinator.defaultCoalescer,
            reconcile: { false }, onFailure: { failures += 1 })
        await coordinator.reconcileNow()
        #expect(failures == 1)
    }

    @Test("No store yet is a silent skip, not a failure")
    func missingStoreSkipsSilently() async {
        var failures = 0
        let coordinator = SpotlightCoordinator(
            coalescer: SpotlightCoordinator.defaultCoalescer,
            reconcile: { nil }, onFailure: { failures += 1 })
        await coordinator.reconcileNow()
        #expect(failures == 0)
    }

    enum LaterChange: CaseIterable { case indexingTurnedOff, snippetDeleted }

    @Test("A slow older pass never puts back what was removed", arguments: LaterChange.allCases)
    func passesLandInOrder(_ change: LaterChange) async {
        let library = FakeLibrary()
        let gate = SearchGate()
        library.holdNextPass = gate
        let coordinator = coordinator(for: library)
        let launch = Task { await coordinator.reconcileNow() }
        #expect(await gate.waitUntilEntered())

        switch change {
        case .indexingTurnedOff: library.isEnabled = false
        case .snippetDeleted: library.snippets = ["Kept"]
        }
        let bus = Task { await coordinator.reconcileNow() }
        // Time for a pass that does not wait to finish first.
        try? await Task.sleep(for: .milliseconds(50))
        await gate.release()
        await launch.value
        await bus.value

        #expect(library.indexed == (change == .indexingTurnedOff ? [] : ["Kept"]))
    }

    @Test("Changes during a pass share one more, which reads the newest state")
    func burstsCoalesce() async {
        let library = FakeLibrary()
        let gate = SearchGate()
        library.holdNextPass = gate
        let coordinator = coordinator(for: library)
        coordinator.requestReconcile()
        #expect(await gate.waitUntilEntered())

        for _ in 0..<5 { coordinator.requestReconcile() }
        library.isEnabled = false
        await gate.release()
        await coordinator.waitUnlessCancelled()

        #expect(library.started == 2)
        #expect(library.indexed.isEmpty)
    }

    @Test("A pass that hangs neither blocks a wipe nor undoes it when it lands")
    func hangingPassIsAbandoned() async {
        let library = FakeLibrary()
        let gate = SearchGate()
        library.holdNextPass = gate
        var failures = 0
        let coordinator = coordinator(
            for: library, passLimit: .milliseconds(50), onFailure: { failures += 1 })
        coordinator.requestReconcile()
        #expect(await gate.waitUntilEntered())

        library.isEnabled = false
        coordinator.requestReconcile()
        #expect(await waitUntil { library.indexed.isEmpty }, "the wipe must not wait forever")
        #expect(failures >= 1)

        let started = library.started
        await gate.release()
        #expect(await waitUntil { library.started > started }, "a late write needs another pass")
        #expect(await waitUntil { library.indexed.isEmpty })
    }

    @Test("An index slower than the limit catches up instead of looping")
    func slowPassesSettle() async {
        let library = FakeLibrary()
        library.passTime = .milliseconds(60)
        let coordinator = coordinator(for: library, passLimit: .milliseconds(20))
        coordinator.requestReconcile()
        #expect(await waitUntil { library.started == 1 })
        coordinator.requestReconcile()
        #expect(await waitUntil { library.started > 1 && library.finished == library.started })
    }

    @Test("A pass that lands in time puts the limit back to normal")
    func limitRecovers() async {
        let library = FakeLibrary()
        let gate = SearchGate()
        library.holdNextPass = gate
        let coordinator = coordinator(for: library, passLimit: .milliseconds(20))
        coordinator.requestReconcile()
        #expect(await waitUntil { coordinator.passesAbandoned == 1 })

        // Asks again each time: a busy machine can abandon a healthy pass too.
        #expect(
            await waitUntil {
                coordinator.requestReconcile()
                return coordinator.passesAbandoned == 0
            })
        await gate.release()
    }

    @Test("A background run that expires stops waiting for a pass that hangs")
    func cancelledWaitReturns() async {
        let library = FakeLibrary()
        let gate = SearchGate()
        library.holdNextPass = gate
        let coordinator = coordinator(for: library)
        coordinator.requestReconcile()
        #expect(await gate.waitUntilEntered())

        let background = Task { await coordinator.waitUnlessCancelled() }
        background.cancel()
        await background.value

        #expect(library.finished == 0)
        await gate.release()
        await coordinator.waitUnlessCancelled()
    }

    private func coordinator(
        for library: FakeLibrary, passLimit: Duration = .seconds(600),
        onFailure: @escaping @MainActor () -> Void = {}
    ) -> SpotlightCoordinator {
        SpotlightCoordinator(
            coalescer: SpotlightCoordinator.defaultCoalescer,
            reconcile: { await library.reconcile() }, onFailure: onFailure, passLimit: passLimit)
    }

    @Test("A relevant burst on the bus drives exactly one reconcile")
    func busBurstReconcilesOnce() async {
        let bus = StoreChangeBus()
        var reconciles = 0
        // Hold every debounce until all ten events have reached the coalescer.
        // A zero-duration yield can flush midway through this very burst.
        let barrier = DebounceTestBarrier(arrivals: 10)
        let coordinator = SpotlightCoordinator(
            coalescer: StoreChangeCoalescer(window: .zero, sleep: { _ in await barrier.sleep() }),
            reconcile: {
                reconciles += 1
                return true
            }, onFailure: {})
        let subscription = coordinator.start(subscribingTo: bus)
        // Await the worker as well as its effects, so the runtime can track
        // this test's dependency on utility-priority work and teardown joins it.
        async let completed: Void = subscription.value
        for _ in 0..<10 { bus.post(.curation) }
        let reconciled = await waitUntil { reconciles > 0 }
        coordinator.stop()
        await barrier.release()
        await completed
        #expect(reconciled, "the subscriber must process the posted burst")
        #expect(reconciles == 1, "a single burst must drive exactly one reconcile")
    }

    @Test("Starting again replaces the previous bus subscription")
    func restartingReplacesSubscription() async {
        let firstBus = StoreChangeBus()
        let secondBus = StoreChangeBus()
        let coordinator = SpotlightCoordinator(
            coalescer: SpotlightCoordinator.defaultCoalescer,
            reconcile: { true }, onFailure: {})

        let previousSubscription = coordinator.start(subscribingTo: firstBus)
        async let previousCompleted: Void = previousSubscription.value
        #expect(firstBus.subscriberCount == 1)
        let currentSubscription = coordinator.start(subscribingTo: secondBus)
        async let currentCompleted: Void = currentSubscription.value

        let unsubscribed = await waitUntil { firstBus.subscriberCount == 0 }
        await previousCompleted
        #expect(unsubscribed, "the canceled subscription must terminate")
        #expect(firstBus.subscriberCount == 0)
        #expect(secondBus.subscriberCount == 1)
        coordinator.stop()
        await currentCompleted
    }

    @Test("A board-only burst drives no reconcile")
    func boardOnlyBurstIsIgnored() async {
        let bus = StoreChangeBus()
        var reconciles = 0
        let coordinator = SpotlightCoordinator(
            coalescer: StoreChangeCoalescer(window: .zero, sleep: { _ in }),
            reconcile: {
                reconciles += 1
                return true
            }, onFailure: {})
        let subscription = coordinator.start(subscribingTo: bus)
        async let completed: Void = subscription.value
        bus.post(.boards)
        try? await Task.sleep(for: .milliseconds(50))
        coordinator.stop()
        await completed
        #expect(reconciles == 0)
    }

    /// Suspend between checks so the utility-priority subscriber gets
    /// scheduled. No wall-clock deadline: a stalled test process would expire
    /// it before the subscriber runs. The suite's time limit fails a lost event.
    private func waitUntil(_ condition: @MainActor () -> Bool) async -> Bool {
        while !condition() {
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return false }
        }
        return true
    }

}
