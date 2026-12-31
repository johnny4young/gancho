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
}
