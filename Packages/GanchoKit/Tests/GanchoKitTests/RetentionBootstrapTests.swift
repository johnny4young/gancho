import Foundation
import GRDB
import Testing

@_spi(GanchoInternal) @testable import GanchoKit

@Suite("Retention bootstrap — fresh-install 30-day default and safe sync/restore promotion")
struct RetentionBootstrapTests {
    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "com.johnny4young.gancho.tests.retention.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-retention-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Fresh install assigns 30-day default; existing store preserves 1-year window")
    func freshVsExistingInstallBootstrap() throws {
        let (freshDefaults, freshSuite) = try makeDefaults()
        let freshDir = try makeTempDir()
        defer {
            freshDefaults.removePersistentDomain(forName: freshSuite)
            try? FileManager.default.removeItem(at: freshDir)
        }

        let fresh = RetentionPolicy.bootstrapIfNeeded(in: freshDefaults, storeDirectory: freshDir)
        #expect(fresh.global == .month)
        #expect(fresh.sensitiveLifetime == 600)
        #expect(RetentionPolicy.isAutoAssignedDefault(in: freshDefaults))
        #expect(RetentionPolicy.load(from: freshDefaults) == fresh)

        // Existing install with gancho.sqlite already on disk and no saved policy.
        let (existingDefaults, existingSuite) = try makeDefaults()
        let existingDir = try makeTempDir()
        defer {
            existingDefaults.removePersistentDomain(forName: existingSuite)
            try? FileManager.default.removeItem(at: existingDir)
        }
        FileManager.default.createFile(
            atPath: existingDir.appendingPathComponent("gancho.sqlite").path, contents: Data())

        let existing = RetentionPolicy.bootstrapIfNeeded(
            in: existingDefaults, storeDirectory: existingDir)
        #expect(existing.global == .year)
        #expect(!RetentionPolicy.isAutoAssignedDefault(in: existingDefaults))
        #expect(RetentionPolicy.load(from: existingDefaults) == existing)
    }

    @Test("Explicit saved policy is preserved across bootstrap and never promoted")
    func explicitChoiceIsRespected() throws {
        let (defaults, suite) = try makeDefaults()
        let dir = try makeTempDir()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        _ = RetentionPolicy.bootstrapIfNeeded(in: defaults, storeDirectory: dir)
        #expect(RetentionPolicy.isAutoAssignedDefault(in: defaults))

        // Saving explicitly clears the auto-assigned marker even if the window stays `.month`.
        RetentionPolicy(global: .month, sensitiveLifetime: 300).save(to: defaults)
        #expect(!RetentionPolicy.isAutoAssignedDefault(in: defaults))
        #expect(RetentionPolicy.promoteAutoAssignedDefaultIfNeeded(in: defaults) == nil)
        #expect(RetentionPolicy.load(from: defaults).global == .month)
        #expect(RetentionPolicy.load(from: defaults).sensitiveLifetime == 300)

        let relaunched = RetentionPolicy.bootstrapIfNeeded(in: defaults, storeDirectory: dir)
        #expect(relaunched.global == .month)
        #expect(relaunched.sensitiveLifetime == 300)
    }

    @Test(
        "iOS legacy adoption never clobbers fresh-install 30-day default and preserves custom legacy policy"
    )
    func legacyAdoptionOrdering() throws {
        // Case 1: Fresh install — empty legacy must not write `.year` into shared.
        let (legacyFresh, legacyFreshSuite) = try makeDefaults()
        let (sharedFresh, sharedFreshSuite) = try makeDefaults()
        let freshDir = try makeTempDir()
        defer {
            legacyFresh.removePersistentDomain(forName: legacyFreshSuite)
            sharedFresh.removePersistentDomain(forName: sharedFreshSuite)
            try? FileManager.default.removeItem(at: freshDir)
        }

        #expect(!RetentionPolicy.adoptLegacyIfPresent(from: legacyFresh, to: sharedFresh))
        let freshBoot = RetentionPolicy.bootstrapIfNeeded(in: sharedFresh, storeDirectory: freshDir)
        #expect(freshBoot.global == .month)
        #expect(RetentionPolicy.isAutoAssignedDefault(in: sharedFresh))

        // Case 2: Legacy install with custom `.quarter` policy in standard defaults.
        let (legacyCustom, legacyCustomSuite) = try makeDefaults()
        let (sharedCustom, sharedCustomSuite) = try makeDefaults()
        defer {
            legacyCustom.removePersistentDomain(forName: legacyCustomSuite)
            sharedCustom.removePersistentDomain(forName: sharedCustomSuite)
        }
        RetentionPolicy(global: .quarter).save(to: legacyCustom)
        #expect(RetentionPolicy.adoptLegacyIfPresent(from: legacyCustom, to: sharedCustom))
        let adopted = RetentionPolicy.bootstrapIfNeeded(in: sharedCustom, storeDirectory: freshDir)
        #expect(adopted.global == .quarter)
        #expect(!RetentionPolicy.isAutoAssignedDefault(in: sharedCustom))

        // Case 3: Already-adopted shared defaults keep their existing value.
        RetentionPolicy(global: .week).save(to: sharedCustom)
        #expect(!RetentionPolicy.adoptLegacyIfPresent(from: legacyCustom, to: sharedCustom))
        #expect(RetentionPolicy.load(from: sharedCustom).global == .week)
    }

    @Test(
        "Two-device iCloud sync: fresh device promotes 30d -> 1y so 200-day remote history emits zero tombstones"
    )
    func twoDeviceSyncPromotionPreventsTombstones() async throws {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let twoHundredDaysAgo = now.addingTimeInterval(-200 * 86_400)
        let (defaults, suite) = try makeDefaults()
        let dir = try makeTempDir()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let initial = RetentionPolicy.bootstrapIfNeeded(in: defaults, storeDirectory: dir)
        #expect(initial.global == .month)
        let store = try GRDBClipboardStore(directory: dir, passphrase: nil)

        // Enabling iCloud sync promotes the untouched fresh-install default before fetch.
        let promoted = try #require(
            RetentionPolicy.promoteAutoAssignedDefaultIfNeeded(in: defaults))
        #expect(promoted.global == .year)
        #expect(!RetentionPolicy.isAutoAssignedDefault(in: defaults))

        let remoteClip = ClipItem(
            createdAt: twoHundredDaysAgo, updatedAt: twoHundredDaysAgo,
            kind: .text, preview: "older synced note", contentHash: "old-synced")
        let applied = try await store.applyRemoteUpsert(
            remoteClip, content: .text("older synced note"), systemFields: Data([1, 2, 3]))
        #expect(applied)

        let summary = try await RetentionEngine(store: store).runPurge(
            policy: RetentionPolicy.load(from: defaults), now: now)
        #expect(summary.totalRowsPurged == 0)
        #expect(try await store.pendingDeletionRecordIDs().isEmpty)
        #expect(try await store.content(for: remoteClip.id) == .text("older synced note"))

        // Non-vacuous check: without promotion (`.month`), the same clip would be tombstoned.
        let unpromoted = try await RetentionEngine(store: store).runPurge(
            policy: RetentionPolicy(global: .month), now: now)
        #expect(unpromoted.byGlobalWindow == 1)
        #expect(try await store.pendingDeletionRecordIDs() == [remoteClip.id.uuidString])
    }

    @Test(
        "Backup restore on fresh install promotes 30d -> 1y and preserves 200-day-old archived clip"
    )
    func backupRestorePromotionPreservesOldClip() async throws {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let twoHundredDaysAgo = now.addingTimeInterval(-200 * 86_400)
        let (defaults, suite) = try makeDefaults()
        let root = try makeTempDir()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let sourceDir = root.appendingPathComponent("source", isDirectory: true)
        let archiveDir = root.appendingPathComponent("backup.ganchoarchive", isDirectory: true)
        let targetDir = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let source = try GRDBClipboardStore(directory: sourceDir, passphrase: nil)
        let oldClip = ClipItem(
            createdAt: twoHundredDaysAgo, updatedAt: twoHundredDaysAgo,
            kind: .text, preview: "archived 200d clip", contentHash: "arch-200d")
        try await source.insert(oldClip, content: .text("archived 200d clip"))
        try await GanchoArchive.export(from: source, to: archiveDir)

        _ = RetentionPolicy.bootstrapIfNeeded(in: defaults, storeDirectory: targetDir)
        let target = try GRDBClipboardStore(directory: targetDir, passphrase: nil)

        // Restore flow promotes untouched fresh-install default before inspecting/restoring.
        _ = RetentionPolicy.promoteAutoAssignedDefaultIfNeeded(in: defaults)
        let policy = RetentionPolicy.load(from: defaults)
        #expect(policy.global == .year)

        let inspection = try await GanchoArchive.inspectRestore(
            from: archiveDir, into: target, policy: policy, now: now)
        #expect(inspection.atRiskByWindow == 0)

        let restoreSummary = try await GanchoArchive.restore(
            from: archiveDir, into: target, protection: .none, policy: policy, now: now)
        #expect(restoreSummary.inserted == 1)

        let purge = try await RetentionEngine(store: target).runPurge(policy: policy, now: now)
        #expect(purge.totalRowsPurged == 0)
        #expect(try await target.content(for: oldClip.id) == .text("archived 200d clip"))
    }
}
