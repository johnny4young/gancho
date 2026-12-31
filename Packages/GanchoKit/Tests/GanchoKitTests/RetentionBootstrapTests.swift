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
        "Editing sensitiveLifetime or perKind preserves auto-assigned marker; changing global clears it"
    )
    func nonGlobalEditsPreserveAutoAssignedMarker() throws {
        // Case 1: Editing sensitiveLifetime and perKind keeps auto-assigned marker,
        // and promotion raises only global while preserving those edits.
        let (defaults, suite) = try makeDefaults()
        let dir = try makeTempDir()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let initial = RetentionPolicy.bootstrapIfNeeded(in: defaults, storeDirectory: dir)
        #expect(initial.global == .month)
        #expect(RetentionPolicy.isAutoAssignedDefault(in: defaults))

        var edited = initial
        edited.sensitiveLifetime = 300
        edited.perKind[.image] = .week
        edited.save(to: defaults, preservingAutoAssignedGlobalFrom: initial)
        #expect(RetentionPolicy.isAutoAssignedDefault(in: defaults))
        #expect(RetentionPolicy.load(from: defaults) == edited)

        let promoted = try #require(
            RetentionPolicy.promoteAutoAssignedDefaultIfNeeded(in: defaults))
        #expect(promoted.global == .year)
        #expect(promoted.sensitiveLifetime == 300)
        #expect(promoted.perKind == [.image: .week])
        #expect(!RetentionPolicy.isAutoAssignedDefault(in: defaults))

        // Case 2: Changing global away and back clears the marker permanently.
        let (globalDefaults, globalSuite) = try makeDefaults()
        defer { globalDefaults.removePersistentDomain(forName: globalSuite) }
        let fresh = RetentionPolicy.bootstrapIfNeeded(in: globalDefaults, storeDirectory: dir)
        let weekPolicy = RetentionPolicy(global: .week)
        weekPolicy.save(to: globalDefaults, preservingAutoAssignedGlobalFrom: fresh)
        #expect(!RetentionPolicy.isAutoAssignedDefault(in: globalDefaults))
        RetentionPolicy(global: .month).save(
            to: globalDefaults, preservingAutoAssignedGlobalFrom: weekPolicy)
        #expect(!RetentionPolicy.isAutoAssignedDefault(in: globalDefaults))
        #expect(RetentionPolicy.promoteAutoAssignedDefaultIfNeeded(in: globalDefaults) == nil)

        // Case 3: Explicit save(to:) with .month still clears the marker (e.g. snapshot import).
        let (explicitDefaults, explicitSuite) = try makeDefaults()
        defer { explicitDefaults.removePersistentDomain(forName: explicitSuite) }
        _ = RetentionPolicy.bootstrapIfNeeded(in: explicitDefaults, storeDirectory: dir)
        RetentionPolicy(global: .month).save(to: explicitDefaults)
        #expect(!RetentionPolicy.isAutoAssignedDefault(in: explicitDefaults))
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

    @Test(
        "Bootstrap detects existing store recovery artifacts when gancho.sqlite is absent at top level",
        arguments: [
            ".store-restore-in-progress.json",
            ".pending-restore.json",
            ".store-recovery.json",
            ".unreadable-1760000000"
        ]
    )
    func bootstrapDetectsExistingStoreRecoveryArtifacts(marker: String) throws {
        let (defaults, suite) = try makeDefaults()
        let dir = try makeTempDir()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let markerURL = dir.appendingPathComponent(marker)
        if marker.hasPrefix(".unreadable-") {
            try FileManager.default.createDirectory(
                at: markerURL, withIntermediateDirectories: true)
        } else {
            try Data("{}".utf8).write(to: markerURL)
        }

        let policy = RetentionPolicy.bootstrapIfNeeded(in: defaults, storeDirectory: dir)
        #expect(policy.global == .year)
        #expect(!RetentionPolicy.isAutoAssignedDefault(in: defaults))
    }

    @Test(
        "Scheduled archive replace promotes auto-assigned 30d default and preserves 200-day clip"
    )
    func scheduledArchiveReplacePromotionPreservesOldClip() async throws {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let twoHundredDaysAgo = now.addingTimeInterval(-200 * 86_400)
        let (defaults, suite) = try makeDefaults()
        let root = try makeTempDir()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let liveDir = root.appendingPathComponent("live", isDirectory: true)
        try FileManager.default.createDirectory(at: liveDir, withIntermediateDirectories: true)
        let initial = RetentionPolicy.bootstrapIfNeeded(in: defaults, storeDirectory: liveDir)
        #expect(initial.global == .month)
        #expect(RetentionPolicy.isAutoAssignedDefault(in: defaults))

        // Seed an archived copy with a 200-day-old clip and schedule a replace.
        let key = String(repeating: "ab", count: 32)
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: key, sync: nil))
        let archiveName = ".unreadable-1760000000"
        let archiveDir = liveDir.appendingPathComponent(archiveName, isDirectory: true)
        let oldClip = ClipItem(
            createdAt: twoHundredDaysAgo, updatedAt: twoHundredDaysAgo,
            kind: .text, preview: "archived 200d clip", contentHash: "sched-200d")
        do {
            let archived = try GRDBClipboardStore(directory: archiveDir, passphrase: key)
            try await archived.insert(oldClip, content: .text("archived 200d clip"))
        }
        let archive = try #require(
            ArchivedStoreRecovery.discover(in: liveDir, keychain: keychain).first)
        try ArchivedStoreRecovery.scheduleRestore(archive, in: liveDir, keychain: keychain)
        #expect(ArchivedStoreRecovery.hasPendingRestore(in: liveDir))

        let hadPending =
            ArchivedStoreRecovery.hasPendingRestore(in: liveDir)
            || ArchivedStoreRecovery.hasInterruptedRestore(in: liveDir)
        let applied = try ArchivedStoreRecovery.applyPendingRestoreIfNeeded(
            in: liveDir, keychain: keychain)
        #expect(applied)
        #expect(!ArchivedStoreRecovery.hasPendingRestore(in: liveDir))

        if hadPending, !ArchivedStoreRecovery.hasPendingRestore(in: liveDir),
            !ArchivedStoreRecovery.hasInterruptedRestore(in: liveDir)
        {
            _ = RetentionPolicy.promoteAutoAssignedDefaultIfNeeded(in: defaults)
        }
        let restored = try GRDBClipboardStore(directory: liveDir, passphrase: key)
        let policy = RetentionPolicy.load(from: defaults)
        #expect(policy.global == .year)
        #expect(!RetentionPolicy.isAutoAssignedDefault(in: defaults))

        let purge = try await RetentionEngine(store: restored).runPurge(policy: policy, now: now)
        #expect(purge.totalRowsPurged == 0)
        #expect(try await restored.content(for: oldClip.id) == .text("archived 200d clip"))
    }

    @Test(
        "effectivePolicyForRestore previews promotion without mutating defaults and rollback restores marker"
    )
    func restorePreviewAndRollbackHelpers() throws {
        let (defaults, suite) = try makeDefaults()
        let dir = try makeTempDir()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let fresh = RetentionPolicy.bootstrapIfNeeded(in: defaults, storeDirectory: dir)
        #expect(fresh.global == .month)
        #expect(RetentionPolicy.isAutoAssignedDefault(in: defaults))

        let preview = RetentionPolicy.effectivePolicyForRestore(in: defaults)
        #expect(preview.global == .year)
        #expect(RetentionPolicy.load(from: defaults).global == .month)
        #expect(RetentionPolicy.isAutoAssignedDefault(in: defaults))

        // Simulate restore start + failure rollback.
        let promoted = try #require(
            RetentionPolicy.promoteAutoAssignedDefaultIfNeeded(in: defaults))
        #expect(promoted.global == .year)
        #expect(!RetentionPolicy.isAutoAssignedDefault(in: defaults))

        RetentionPolicy.restoreAutoAssignedDefault(fresh, in: defaults)
        #expect(RetentionPolicy.load(from: defaults) == fresh)
        #expect(RetentionPolicy.isAutoAssignedDefault(in: defaults))

        // Non-fresh policies are ignored by restoreAutoAssignedDefault.
        RetentionPolicy.restoreAutoAssignedDefault(RetentionPolicy(global: .quarter), in: defaults)
        #expect(RetentionPolicy.load(from: defaults) == fresh)
        #expect(RetentionPolicy.isAutoAssignedDefault(in: defaults))

        // Explicit `.month` is never previewed as `.year`.
        RetentionPolicy(global: .month, sensitiveLifetime: 300).save(to: defaults)
        #expect(RetentionPolicy.effectivePolicyForRestore(in: defaults).global == .month)
        #expect(!RetentionPolicy.isAutoAssignedDefault(in: defaults))
    }

    @Test(
        "Corrupt saved data does not block adoptLegacyIfPresent and never tightens bootstrapIfNeeded"
    )
    func corruptSavedPolicyHandling() throws {
        let (legacy, legacySuite) = try makeDefaults()
        let (shared, sharedSuite) = try makeDefaults()
        let dir = try makeTempDir()
        defer {
            legacy.removePersistentDomain(forName: legacySuite)
            shared.removePersistentDomain(forName: sharedSuite)
            try? FileManager.default.removeItem(at: dir)
        }

        shared.set(Data("not-json".utf8), forKey: "retention-policy")
        RetentionPolicy(global: .week).save(to: legacy)

        #expect(RetentionPolicy.adoptLegacyIfPresent(from: legacy, to: shared))
        #expect(RetentionPolicy.load(from: shared).global == .week)
        #expect(!RetentionPolicy.isAutoAssignedDefault(in: shared))

        // bootstrapIfNeeded with corrupt bytes keeps fallback `.year` instead of tightening.
        let (corruptDefaults, corruptSuite) = try makeDefaults()
        defer { corruptDefaults.removePersistentDomain(forName: corruptSuite) }
        corruptDefaults.set(Data("not-json".utf8), forKey: "retention-policy")
        let bootstrapped = RetentionPolicy.bootstrapIfNeeded(
            in: corruptDefaults, storeDirectory: dir)
        #expect(bootstrapped.global == .year)
        #expect(!RetentionPolicy.isAutoAssignedDefault(in: corruptDefaults))
    }
}
