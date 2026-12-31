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

        let preview = RetentionPolicy.effectivePolicyForRestore(in: defaults)
        #expect(RetentionPolicy.load(from: defaults).global == .month, "inspecting changes nothing")
        let inspection = try await GanchoArchive.inspectRestore(
            from: archiveDir, into: target, policy: preview, now: now)
        #expect(inspection.atRiskByWindow == 0)

        let restoreSummary = try await RetentionPolicy.withRestorePolicy(
            in: defaults, syncIsOn: { false },
            { policy in
                try await GanchoArchive.restore(
                    from: archiveDir, into: target, protection: .none, policy: policy, now: now)
            })
        #expect(restoreSummary.inserted == 1)

        let policy = RetentionPolicy.load(from: defaults)
        #expect(policy.global == .year)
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

    private struct RestoreFailed: Error {}

    /// Runs a restore that fails after `during`, mirroring the policy in memory
    /// the way the Mac model does. Returns the mirrored policy.
    private func failRestore(
        in defaults: UserDefaults, keepingForever: Bool = false, syncIsOn: Bool = false,
        during: () async -> Void = {}
    ) async -> RetentionPolicy {
        var mirrored = RetentionPolicy.load(from: defaults)
        await #expect(throws: RestoreFailed.self) {
            try await RetentionPolicy.withRestorePolicy(
                in: defaults, keepingForever: keepingForever, syncIsOn: { syncIsOn },
                didChange: { new in
                    new.save(to: defaults, preservingAutoAssignedGlobalFrom: mirrored)
                    mirrored = new
                },
                { policy in
                    #expect(RetentionPolicy.load(from: defaults) == policy)
                    #expect(policy.global == (keepingForever ? .never : .year))
                    await during()
                    throw RestoreFailed()
                })
        }
        return mirrored
    }

    @Test("A failed restore brings the fresh-install default back", arguments: [false, true])
    func failedRestoreRollsBack(keepingForever: Bool) async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fresh = RetentionPolicy.bootstrapIfNeeded(in: defaults, storeDirectory: nil)

        let mirrored = await failRestore(in: defaults, keepingForever: keepingForever)
        #expect(mirrored == fresh)
        #expect(RetentionPolicy.load(from: defaults) == fresh)
        #expect(RetentionPolicy.isAutoAssignedDefault(in: defaults))
    }

    @Test(
        "A failed restore keeps the promotion when sync turned on meanwhile",
        arguments: [false, true])
    func failedRestoreKeepsPromotionForSync(keepingForever: Bool) async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        RetentionPolicy.bootstrapIfNeeded(in: defaults, storeDirectory: nil)

        let mirrored = await failRestore(
            in: defaults, keepingForever: keepingForever, syncIsOn: true)
        #expect(mirrored.global == .year)
        #expect(RetentionPolicy.load(from: defaults).global == .year)
        #expect(!RetentionPolicy.isAutoAssignedDefault(in: defaults))
    }

    @Test(
        "A limit saved while a failing restore runs stays, even the one it promoted to",
        arguments: [RetentionPolicy.Window.week, .year])
    func limitChosenDuringRestoreStays(window: RetentionPolicy.Window) async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        RetentionPolicy.bootstrapIfNeeded(in: defaults, storeDirectory: nil)

        _ = await failRestore(in: defaults) {
            RetentionPolicy(global: window).save(to: defaults)
        }
        #expect(RetentionPolicy.load(from: defaults).global == window)
        #expect(!RetentionPolicy.isAutoAssignedDefault(in: defaults))
    }

    @Test("A failed restore keeps the promotion an overlapping restore used")
    func overlappingRestoreKeepsPromotion() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        RetentionPolicy.bootstrapIfNeeded(in: defaults, storeDirectory: nil)

        let mirrored = await failRestore(in: defaults) {
            let used = await RetentionPolicy.withRestorePolicy(
                in: defaults, syncIsOn: { false }, { $0.global })
            #expect(used == .year)
        }
        #expect(mirrored.global == .year)
        #expect(RetentionPolicy.load(from: defaults).global == .year)
        #expect(!RetentionPolicy.isAutoAssignedDefault(in: defaults))
    }

    @Test("A scheduled restore promotes the default at launch, before the store opens")
    func scheduledRestorePromotesAtLaunch() throws {
        let (defaults, suite) = try makeDefaults()
        let dir = try makeTempDir()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        RetentionPolicy.bootstrapIfNeeded(in: defaults, storeDirectory: dir)
        #expect(
            RetentionPolicy.bootstrapIfNeeded(in: defaults, storeDirectory: dir).global == .month,
            "a plain relaunch keeps the default")

        try Data("{}".utf8).write(
            to: dir.appendingPathComponent(ArchivedStoreRecovery.pendingRestoreJournalName))
        let launched = RetentionPolicy.bootstrapIfNeeded(in: defaults, storeDirectory: dir)
        #expect(launched.global == .year)
        #expect(RetentionPolicy.load(from: defaults).global == .year)
        #expect(!RetentionPolicy.isAutoAssignedDefault(in: defaults))
    }

    @Test("A restore never promotes an explicit 30-day choice")
    func restoreRespectsExplicitMonth() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        RetentionPolicy(global: .month).save(to: defaults)

        let used = await RetentionPolicy.withRestorePolicy(
            in: defaults, syncIsOn: { false }, { $0.global })
        #expect(used == .month)
        #expect(RetentionPolicy.load(from: defaults).global == .month)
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
