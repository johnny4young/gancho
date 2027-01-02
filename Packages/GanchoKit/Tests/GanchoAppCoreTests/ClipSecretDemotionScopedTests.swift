import ClipboardCore
import Foundation
import GanchoAI
import GanchoKit
import Testing

@testable import GanchoAppCore

private actor ScopedRecordingSyncEngine: SyncEngine {
    private(set) var enqueued: [ClipItem] = []

    func start() async throws {}
    func stop() async {}
    func enqueue(_ items: [ClipItem]) async { enqueued.append(contentsOf: items) }
    func enqueueDeletion(ids: [UUID]) async {}
    func enqueue(boards: [Pinboard]) async {}
    func enqueueBoardDeletion(ids: [UUID]) async {}
}

@Suite("ClipSecretDemotionController — scoped per-finding exceptions")
struct ClipSecretDemotionScopedTests {
    private let awsKey = "AKIA" + "IOSFODNN7EXAMPLE"
    private let awsKey2 = "AKIA" + "I44QH8DHBEXAMPLE"
    private let githubTok = "ghp_" + String(repeating: "A1b2", count: 9)
    private let keyed = SecretDetectionPolicy(
        exceptionKey: SecretExceptionKey(
            bytes: Data(repeating: 7, count: SecretExceptionKey.byteCount)))

    private func makeStore() throws -> GRDBClipboardStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "gancho-demotion-scoped-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try GRDBClipboardStore(directory: dir)
    }

    private func ingest(
        _ text: String, into store: GRDBClipboardStore, sync: ScopedRecordingSyncEngine
    ) async throws -> ClipItem {
        try await ClipIngestionCoordinator().ingest(
            PasteboardCapture(payload: .text(text), sourceAppBundleID: "com.test"),
            configuration: .init(tier: .pro, intelligence: IntelligencePreferences()),
            store: store,
            syncEngine: sync
        ).item
    }

    private enum TestFailure: Error { case expectedLoadedSummaries }

    private func loadSummaries(
        _ item: ClipItem,
        policy: SecretDetectionPolicy,
        store: GRDBClipboardStore
    ) async throws -> ([ClipSecretDemotionController.FindingSummary], String) {
        let controller = ClipSecretDemotionController()
        guard
            case .loaded(let summaries, let hash) = await controller.findingSummaries(
                for: item, policy: policy, store: store)
        else {
            throw TestFailure.expectedLoadedSummaries
        }
        return (summaries, hash)
    }

    @Test("Partial allow keeps clip sensitive, hides selected finding, and demotes on last allow")
    func partialAllowThenPromoteToFull() async throws {
        let store = try makeStore()
        let sync = ScopedRecordingSyncEngine()
        let controller = ClipSecretDemotionController()
        let text = "aws=\(awsKey)\ngh=\(githubTok)"
        let item = try await ingest(text, into: store, sync: sync)

        let (summaries, hash) = try await loadSummaries(item, policy: keyed, store: store)
        #expect(summaries.count == 2)
        for summary in summaries {
            #expect(!summary.id.contains(awsKey) && !summary.id.contains(githubTok))
        }

        let awsSummary = try #require(summaries.first { $0.primaryCategory == .awsAccessKey })
        let enqueuedBefore = await sync.enqueued.count
        guard
            case .partiallyAllowed(let partialException, let remainingCount) =
                await controller.markNotSecret(
                    item, selectedGroupIDs: [awsSummary.id], expectedContentHash: hash,
                    policy: keyed, store: store, syncEngine: sync)
        else {
            Issue.record("Expected .partiallyAllowed")
            return
        }
        #expect(remainingCount == 1 && !partialException.allowsFullText)
        #expect(try await store.item(id: item.id)?.isSensitive == true)
        #expect(await sync.enqueued.count == enqueuedBefore)

        var updatedPolicy = keyed
        updatedPolicy.allow(partialException)
        #expect(!updatedPolicy.wasDemoted(clipID: item.id))
        let detector = SensitiveDataDetector()
        #expect(!detector.shouldConceal("note \(awsKey) done", policy: updatedPolicy))
        #expect(detector.shouldConceal("note \(githubTok) done", policy: updatedPolicy))
        #expect(detector.shouldConceal(text, policy: updatedPolicy))
        #expect(
            await controller.detectedSummary(for: item, policy: updatedPolicy, store: store)
                == .init(primaryCategory: .githubToken, additionalCount: 0))

        let (remaining, hash2) = try await loadSummaries(item, policy: updatedPolicy, store: store)
        #expect(remaining.count == 1)
        guard
            case .demoted(let updated, _, let fullException?) = await controller.markNotSecret(
                item, selectedGroupIDs: [remaining[0].id], expectedContentHash: hash2,
                policy: updatedPolicy, store: store, syncEngine: sync)
        else {
            Issue.record("Expected .demoted")
            return
        }
        updatedPolicy.allow(fullException)
        #expect(!updated.isSensitive && updatedPolicy.exceptionCount == 1)
        #expect(updatedPolicy.wasDemoted(clipID: updated.id))
        #expect(!detector.shouldConceal("note \(awsKey) done", policy: updatedPolicy))
        #expect(!detector.shouldConceal("note \(githubTok) done", policy: updatedPolicy))
    }

    @Test("Fixed-header finding cannot be partially allowed; full selection skips its fragment")
    func pemAndAwsPartialRules() async throws {
        let store = try makeStore()
        let sync = ScopedRecordingSyncEngine()
        let controller = ClipSecretDemotionController()
        let header = "-----BEGIN PRIV" + "ATE KEY-----"
        let text = "\(header)\nMIIEvAIBADANBgkqhkiG9w0BAQEFAASC\nkey=\(awsKey)"
        let item = try await ingest(text, into: store, sync: sync)

        guard
            case .loaded(let summaries, let hash) = await controller.findingSummaries(
                for: item, policy: keyed, store: store)
        else {
            Issue.record("Expected loaded summaries")
            return
        }
        let pem = try #require(summaries.first { $0.primaryCategory == .pemPrivateKey })
        let aws = try #require(summaries.first { $0.primaryCategory == .awsAccessKey })
        #expect(!pem.allowsFragmentException)

        let pemOnly = await controller.markNotSecret(
            item, selectedGroupIDs: [pem.id], expectedContentHash: hash,
            policy: keyed, store: store, syncEngine: sync)
        #expect(pemOnly == .requiresFullClipSelection)
        #expect(try await store.item(id: item.id)?.isSensitive == true)

        let awsOnly = await controller.markNotSecret(
            item, selectedGroupIDs: [aws.id], expectedContentHash: hash,
            policy: keyed, store: store, syncEngine: sync)
        guard case .partiallyAllowed(_, let remaining) = awsOnly else {
            Issue.record("Expected .partiallyAllowed, got \(awsOnly)")
            return
        }
        #expect(remaining == 1)
        #expect(try await store.item(id: item.id)?.isSensitive == true)

        let both = await controller.markNotSecret(
            item, selectedGroupIDs: [pem.id, aws.id], expectedContentHash: hash,
            policy: keyed, store: store, syncEngine: sync)
        guard case .demoted(_, _, let exception?) = both else {
            Issue.record("Expected .demoted with exception")
            return
        }
        #expect(exception.fragmentHashes.count == 1)
    }

    @Test("Same-category secrets on one line have distinct IDs and scope independently")
    func twoSecretsSameLineScopeIndependently() async throws {
        let store = try makeStore()
        let sync = ScopedRecordingSyncEngine()
        let controller = ClipSecretDemotionController()
        let item = try await ingest("a=\(awsKey) b=\(awsKey2)", into: store, sync: sync)

        guard
            case .loaded(let summaries, let hash) = await controller.findingSummaries(
                for: item, policy: keyed, store: store)
        else {
            Issue.record("Expected loaded summaries")
            return
        }
        #expect(summaries.count == 2)
        #expect(summaries[0].id != summaries[1].id)

        guard
            case .partiallyAllowed(let exception, let remaining) = await controller.markNotSecret(
                item, selectedGroupIDs: [summaries[0].id], expectedContentHash: hash,
                policy: keyed, store: store, syncEngine: sync)
        else {
            Issue.record("Expected .partiallyAllowed")
            return
        }
        #expect(remaining == 1)
        var policy = keyed
        policy.allow(exception)
        #expect(!SensitiveDataDetector().shouldConceal(awsKey, policy: policy))
        #expect(SensitiveDataDetector().shouldConceal(awsKey2, policy: policy))
    }

    @Test("Stale hash, unknown ID, empty selection, keyless partial, and key unlock behave safely")
    func failClosedGuardsAndKeyUnlock() async throws {
        let store = try makeStore()
        let sync = ScopedRecordingSyncEngine()
        let controller = ClipSecretDemotionController()
        let item = try await ingest("a=\(awsKey)\nb=\(githubTok)", into: store, sync: sync)

        // Load keyless first; IDs stay valid once the Keychain key unlocks before confirm.
        guard
            case .loaded(let keylessSummaries, let hash) = await controller.findingSummaries(
                for: item, policy: .default, store: store)
        else {
            Issue.record("Expected loaded summaries")
            return
        }
        let stale = await controller.markNotSecret(
            item, selectedGroupIDs: [keylessSummaries[0].id],
            expectedContentHash: "wrong-hash", policy: keyed, store: store, syncEngine: sync)
        #expect(stale == .findingsChanged)

        let unknown = await controller.markNotSecret(
            item, selectedGroupIDs: ["nonexistent-id"],
            expectedContentHash: hash, policy: keyed, store: store, syncEngine: sync)
        #expect(unknown == .findingsChanged)

        let empty = await controller.markNotSecret(
            item, selectedGroupIDs: [],
            expectedContentHash: hash, policy: keyed, store: store, syncEngine: sync)
        #expect(empty == .noSelection)

        let keylessPartial = await controller.markNotSecret(
            item, selectedGroupIDs: [keylessSummaries[0].id],
            expectedContentHash: hash, policy: .default, store: store, syncEngine: sync)
        #expect(keylessPartial == .keyUnavailableForPartialAllow)

        // Key appearing between load and confirm still matches IDs.
        let unlocked = await controller.markNotSecret(
            item, selectedGroupIDs: [keylessSummaries[0].id],
            expectedContentHash: hash, policy: keyed, store: store, syncEngine: sync)
        guard case .partiallyAllowed = unlocked else {
            Issue.record("Expected .partiallyAllowed after key unlock, got \(unlocked)")
            return
        }

        // Missing clip returns .unavailable instead of an empty list.
        let missing = ClipItem(
            id: UUID(), kind: .secret, preview: "●●●●", contentHash: "x", isSensitive: true)
        #expect(
            await controller.findingSummaries(for: missing, policy: keyed, store: store)
                == .unavailable)
    }

    @Test("Disabled category group and normalized URL agree between summary and confirm")
    func disabledGroupAndNormalizedURLAgree() async throws {
        let store = try makeStore()
        let sync = ScopedRecordingSyncEngine()
        let controller = ClipSecretDemotionController()
        let raw = "  https://admin:" + "Sup3r$ecret123@example.com/hook?utm_source=docs&keep=1  "
        let item = try await ingest(raw, into: store, sync: sync)
        var disabled = keyed
        disabled.disabledGroups.insert(.passwords)

        guard
            case .loaded(let summaries, let hash) = await controller.findingSummaries(
                for: item, policy: disabled, store: store)
        else {
            Issue.record("Expected loaded summaries")
            return
        }
        #expect(summaries.count == 1)
        let outcome = await controller.markNotSecret(
            item, selectedGroupIDs: [summaries[0].id], expectedContentHash: hash,
            policy: disabled, store: store, syncEngine: sync)
        guard case .demoted(let updated, _, let exception?) = outcome else {
            Issue.record("Expected .demoted with exception")
            return
        }
        #expect(updated.kind == .url)
        #expect(!exception.fragmentHashes.isEmpty)
    }

    @Test("A partial selection holding a fixed header allows nothing")
    func partialSelectionWithFixedHeaderAllowsNothing() async throws {
        let store = try makeStore()
        let sync = ScopedRecordingSyncEngine()
        let pem = "-----BEGIN PRIV" + "ATE KEY-----"
        let pgp = "-----BEGIN PGP PRIV" + "ATE KEY BLOCK-----"
        let item = try await ingest("\(pem)\n\(pgp)\nkey=\(awsKey)", into: store, sync: sync)
        let (summaries, hash) = try await loadSummaries(item, policy: keyed, store: store)
        #expect(summaries.count == 3)

        let chosen = summaries.filter { $0.primaryCategory != .pgpPrivateKey }.map(\.id)
        let outcome = await ClipSecretDemotionController().markNotSecret(
            item, selectedGroupIDs: Set(chosen), expectedContentHash: hash,
            policy: keyed, store: store, syncEngine: sync)
        #expect(outcome == .requiresFullClipSelection)
    }
}
