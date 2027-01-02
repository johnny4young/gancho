import Foundation
import GanchoAppCore
import GanchoKit
import Testing

@MainActor
@Suite("Restore queue: overlapping restores and imports")
struct RestoreQueueTests {
    private struct RestoreFailed: Error {}

    /// Starts a "Keep forever" restore, overlaps an import planned and run while
    /// it is still going, then ends the restore and the import as asked.
    private func overlap(
        starting policy: RetentionPolicy?, restoreFails: Bool, importFails: Bool
    ) async throws -> (planned: RetentionPolicy.Window?, final: RetentionPolicy.Window) {
        let suite = "com.johnny4young.gancho.tests.restore-queue.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        if let policy {
            policy.save(to: defaults)
        } else {
            RetentionPolicy.bootstrapIfNeeded(in: defaults, storeDirectory: nil)
        }
        let queue = RestoreQueue()
        let (started, didStart) = AsyncStream<Void>.makeStream()
        let (gate, open) = AsyncStream<Void>.makeStream()

        let restore = Task {
            try await queue.run {
                try await RetentionPolicy.withRestorePolicy(
                    in: defaults, keepingForever: true, syncIsOn: { false },
                    { _ in
                        didStart.finish()
                        for await _ in gate {}
                        if restoreFails { throw RestoreFailed() }
                    })
            }
        }
        for await _ in started {}
        #expect(RetentionPolicy.load(from: defaults).global == .never)

        var planned: RetentionPolicy.Window?
        let importing = Task {
            planned = await queue.run {
                RetentionPolicy.effectivePolicyForRestore(in: defaults).global
            }
            try await queue.run {
                try await RetentionPolicy.withRestorePolicy(
                    in: defaults, syncIsOn: { false },
                    { _ in if importFails { throw RestoreFailed() } })
            }
        }
        // Lets an import that does not wait overlap the restore.
        for _ in 0..<20 { await Task.yield() }
        open.finish()
        _ = await restore.result
        _ = await importing.result
        return (planned, RetentionPolicy.load(from: defaults).global)
    }

    @Test("A failed restore gives the chosen limit back when an import overlapped it")
    func failedRestoreIsNotStranded() async throws {
        let result = try await overlap(
            starting: RetentionPolicy(global: .week), restoreFails: true, importFails: false)
        #expect(result.planned == .week, "the import never plans under the temporary limit")
        #expect(result.final == .week)
    }

    @Test("A new install keeps only the limit the operations that succeeded need")
    func freshDefaultSettles() async throws {
        let bothFail = try await overlap(starting: nil, restoreFails: true, importFails: true)
        #expect(bothFail.final == .month)
        let importWorks = try await overlap(starting: nil, restoreFails: true, importFails: false)
        #expect(importWorks.planned == .year)
        #expect(importWorks.final == .year)
        let restoreWorks = try await overlap(starting: nil, restoreFails: false, importFails: true)
        #expect(restoreWorks.final == .never)
    }
}
