import Foundation
import Testing

@testable import GanchoAppCore

@Suite("ExternalStoreChangeCoordinator — coalesces CLI/MCP bursts into one curation event")
struct ExternalStoreChangeCoordinatorTests {
    @MainActor
    @Test("Burst of external signals publishes exactly one .curation on StoreChangeBus")
    func burstCoalescesToSingleCuration() async throws {
        let bus = StoreChangeBus()
        let stream = bus.subscribe()
        let collected = CollectedChanges()
        let listener = Task {
            for await change in stream {
                collected.append(change)
            }
        }
        defer { listener.cancel() }

        let gate = SleepGate()
        var refreshCount = 0
        let coordinator = ExternalStoreChangeCoordinator(
            bus: bus,
            coalesceWindow: .milliseconds(250),
            sleep: { _ in await gate.wait() },
            onCoalescedChange: { refreshCount += 1 })
        defer { coordinator.stop() }

        coordinator.signalReceived()
        coordinator.signalReceived()
        coordinator.signalReceived()
        await gate.waitForSleeper()
        gate.release()

        try await waitUntil { collected.values.count == 1 && refreshCount == 1 }
        #expect(collected.values == [.curation])
        #expect(refreshCount == 1)

        // Baseline data_version seed does not emit; an advance emits once.
        coordinator.checkDataVersion(4)
        coordinator.checkDataVersion(4)
        coordinator.checkDataVersion(5)
        await gate.waitForSleeper()
        gate.release()

        try await waitUntil { collected.values.count == 2 && refreshCount == 2 }
        #expect(collected.values == [.curation, .curation])
        #expect(refreshCount == 2)
    }

    @MainActor
    @Test("data_version guard ignores spoofed signals and deduplicates signal + activation")
    func dataVersionGuardDeduplicatesAndBlocksSpoofedSignals() async throws {
        let bus = StoreChangeBus()
        let stream = bus.subscribe()
        let collected = CollectedChanges()
        let listener = Task {
            for await change in stream {
                collected.append(change)
            }
        }
        defer { listener.cancel() }

        let gate = SleepGate()
        let versionBox = VersionBox(10)
        var refreshCount = 0
        let coordinator = ExternalStoreChangeCoordinator(
            bus: bus,
            coalesceWindow: .milliseconds(250),
            sleep: { _ in await gate.wait() },
            readDataVersion: { versionBox.current },
            onCoalescedChange: { refreshCount += 1 })
        defer { coordinator.stop() }

        await coordinator.seedBaseline()

        // Unchanged data_version (spoofed signal or activation without external commit) is ignored.
        coordinator.signalReceived()
        await gate.waitForSleeper()
        gate.release()
        await Task.yield()
        #expect(refreshCount == 0)
        #expect(collected.values.isEmpty)

        // External write bumps data_version; Darwin signal + activation produce only ONE refresh.
        versionBox.set(11)
        coordinator.signalReceived()
        await gate.waitForSleeper()
        gate.release()
        try await waitUntil { refreshCount == 1 && collected.values.count == 1 }

        coordinator.signalReceived()
        await gate.waitForSleeper()
        gate.release()
        await Task.yield()
        #expect(refreshCount == 1)
        #expect(collected.values == [.curation])
    }

    @MainActor
    @Test("stop() cancels in-flight publication and thrown sleep does not wedge future signals")
    func stopCancelsPublicationAndSleepErrorDoesNotWedge() async throws {
        let bus = StoreChangeBus()
        let stream = bus.subscribe()
        let collected = CollectedChanges()
        let listener = Task {
            for await change in stream {
                collected.append(change)
            }
        }
        defer { listener.cancel() }

        let gate = SleepGate()
        let failOnce = FailOnceBox()
        var refreshCount = 0
        let coordinator = ExternalStoreChangeCoordinator(
            bus: bus,
            coalesceWindow: .milliseconds(250),
            sleep: { _ in
                if failOnce.consumeFailure() {
                    throw CancellationError()
                }
                await gate.wait()
            },
            onCoalescedChange: { refreshCount += 1 })
        defer { coordinator.stop() }

        // First sleep throws; coordinator must recover on the next signal.
        coordinator.signalReceived()
        try await waitUntil { failOnce.hasConsumed }
        await Task.yield()
        #expect(refreshCount == 0)

        coordinator.signalReceived()
        await gate.waitForSleeper()
        gate.release()
        try await waitUntil { refreshCount == 1 && collected.values.count == 1 }
        #expect(collected.values == [.curation])

        // Calling stop() during an in-flight refresh suppresses post-stop publication.
        let stopGate = SleepGate()
        let stoppedRefreshDone = FlagBox()
        var stoppingCoordinator: ExternalStoreChangeCoordinator?
        stoppingCoordinator = ExternalStoreChangeCoordinator(
            bus: bus,
            coalesceWindow: .milliseconds(250),
            sleep: { _ in await stopGate.wait() },
            onCoalescedChange: {
                stoppingCoordinator?.stop()
                stoppedRefreshDone.set()
            })
        stoppingCoordinator?.signalReceived()
        await stopGate.waitForSleeper()
        stopGate.release()
        try await waitUntil { stoppedRefreshDone.value }
        await Task.yield()
        #expect(collected.values == [.curation])
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(3),
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                Issue.record("Timed out waiting for coordinator condition")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private final class SleepGate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Void, Never>?
    private var sleeperArrival: CheckedContinuation<Void, Never>?
    private var hasSleeper = false

    func wait() async {
        await withCheckedContinuation { continuation in
            let notifyArrival: CheckedContinuation<Void, Never>? = lock.withLock {
                waiter = continuation
                hasSleeper = true
                let arrival = sleeperArrival
                sleeperArrival = nil
                return arrival
            }
            notifyArrival?.resume()
        }
    }

    func waitForSleeper() async {
        let alreadyWaiting = lock.withLock { hasSleeper }
        if alreadyWaiting { return }
        await withCheckedContinuation { continuation in
            let resumeImmediately = lock.withLock { () -> Bool in
                if hasSleeper { return true }
                sleeperArrival = continuation
                return false
            }
            if resumeImmediately { continuation.resume() }
        }
    }

    func release() {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock {
            hasSleeper = false
            let c = waiter
            waiter = nil
            return c
        }
        cont?.resume()
    }
}

private final class CollectedChanges: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [StoreChange] = []
    func append(_ value: StoreChange) { lock.withLock { items.append(value) } }
    var values: [StoreChange] { lock.withLock { items } }
}

private final class VersionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int
    init(_ initial: Int) { value = initial }
    var current: Int { lock.withLock { value } }
    func set(_ next: Int) { lock.withLock { value = next } }
}

private final class FailOnceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var shouldFail = true
    var hasConsumed: Bool { lock.withLock { !shouldFail } }
    func consumeFailure() -> Bool {
        lock.withLock {
            guard shouldFail else { return false }
            shouldFail = false
            return true
        }
    }
}

private final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.withLock { flag = true } }
    var value: Bool { lock.withLock { flag } }
}
