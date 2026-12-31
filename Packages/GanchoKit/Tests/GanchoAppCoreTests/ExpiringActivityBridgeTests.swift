import Foundation
import Synchronization
import Testing

@testable import GanchoAppCore

private struct ScriptedExpiringActivityRunner: ExpiringActivityRunning {
    enum Mode: Sendable {
        case normal
        case expireMidway(delay: Duration)
        case expiredOnly
    }

    let mode: Mode

    func performExpiringActivity(
        withReason reason: String,
        using block: @escaping @Sendable (Bool) -> Void
    ) {
        switch mode {
        case .normal:
            block(false)
        case .expireMidway(let delay):
            let expirer = Task.detached {
                try? await Task.sleep(for: delay)
                block(true)
            }
            block(false)
            expirer.cancel()
        case .expiredOnly:
            block(true)
        }
    }
}

@Suite("ExpiringActivityBridge — synchronous to async lifetime bridge")
struct ExpiringActivityBridgeTests {
    @Test("Normal completion runs work and returns its result")
    func normalCompletion() async {
        let bridge = ExpiringActivityBridge(
            runner: ScriptedExpiringActivityRunner(mode: .normal))
        let result = await bridge.run(reason: "test") {
            try? await Task.sleep(for: .milliseconds(10))
            return 42
        }
        #expect(result == .completed(42))
    }

    @Test("Mid-run expiration cancels the task and resumes once")
    func expiresMidway() async {
        let bridge = ExpiringActivityBridge(
            runner: ScriptedExpiringActivityRunner(mode: .expireMidway(delay: .milliseconds(25))))
        let result = await bridge.run(reason: "test") {
            var wasCancelled = false
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                wasCancelled = Task.isCancelled
            }
            return wasCancelled
        }
        #expect(result == .completed(true))
    }

    @Test("Expired-only callback resolves immediately as unavailable")
    func expiredOnlyResolvesUnavailable() async {
        let bridge = ExpiringActivityBridge(
            runner: ScriptedExpiringActivityRunner(mode: .expiredOnly))
        let ran = Mutex(false)
        let result = await bridge.run(reason: "test") { () -> Int in
            ran.withLock { $0 = true }
            return 7
        }
        #expect(result == .unavailable)
        #expect(!ran.withLock { $0 })
    }

    @Test("Caller task cancellation propagates to the running operation")
    func callerCancellationPropagates() async {
        let bridge = ExpiringActivityBridge(
            runner: ScriptedExpiringActivityRunner(mode: .normal))
        let entered = Mutex(false)
        let sawCancel = Mutex(false)
        let task = Task {
            await bridge.run(reason: "test") {
                entered.withLock { $0 = true }
                do {
                    try await Task.sleep(for: .milliseconds(400))
                } catch {
                    sawCancel.withLock { $0 = Task.isCancelled }
                }
                return Task.isCancelled
            }
        }
        while !entered.withLock({ $0 }) {
            try? await Task.sleep(for: .milliseconds(5))
        }
        task.cancel()
        let result = await task.value
        #expect(sawCancel.withLock { $0 })
        #expect(result == .completed(true))
    }

    @Test("Expiration arriving before task storage still cancels the task")
    func expirationBeforeTaskStoreCancelsImmediately() async {
        final class CallbackBox: Sendable {
            let block = Mutex<(@Sendable (Bool) -> Void)?>(nil)
        }
        struct CapturingRunner: ExpiringActivityRunning {
            let box: CallbackBox
            func performExpiringActivity(
                withReason reason: String,
                using block: @escaping @Sendable (Bool) -> Void
            ) {
                box.block.withLock { $0 = block }
                block(false)
            }
        }
        let callbacks = CallbackBox()
        let bridge = ExpiringActivityBridge(
            runner: CapturingRunner(box: callbacks),
            beforeTaskStore: {
                let expire = callbacks.block.withLock { $0 }
                expire?(true)
            })
        let result = await bridge.run(reason: "test") {
            do {
                try await Task.sleep(for: .seconds(5))
                return false
            } catch {
                return Task.isCancelled
            }
        }
        #expect(result == .completed(true))
    }
}
