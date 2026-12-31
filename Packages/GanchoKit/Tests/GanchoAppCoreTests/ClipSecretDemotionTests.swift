import ClipboardCore
import Foundation
import GanchoAI
import GanchoKit
import Testing

@testable import GanchoAppCore

private actor RecordingSyncEngine: SyncEngine {
    private(set) var enqueued: [ClipItem] = []
    private(set) var deleted: [UUID] = []

    func start() async throws {}
    func stop() async {}
    func enqueue(_ items: [ClipItem]) async { enqueued.append(contentsOf: items) }
    func enqueueDeletion(ids: [UUID]) async { deleted.append(contentsOf: ids) }
    func enqueue(boards: [Pinboard]) async {}
    func enqueueBoardDeletion(ids: [UUID]) async {}
}

@Suite("ClipSecretDemotionController — Not a secret workflow")
struct ClipSecretDemotionTests {
    private let keyed = SecretDetectionPolicy(
        exceptionKey: SecretExceptionKey(
            bytes: Data(repeating: 3, count: SecretExceptionKey.byteCount)))

    private func makeStore() throws -> GRDBClipboardStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-demotion-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try GRDBClipboardStore(directory: dir)
    }

    @Test("Demoting a false-positive secret unmasks it, queues sync, and prevents re-flagging")
    func demotesSecretAndRemembersException() async throws {
        let store = try makeStore()
        let sync = RecordingSyncEngine()
        let coordinator = ClipIngestionCoordinator()
        let controller = ClipSecretDemotionController()

        let script = """
            #!/usr/bin/env bash
            set -euo pipefail
            DB_PASSWORD=Sup3r$ecret!
            echo "done"
            """
        let capture = PasteboardCapture(payload: .text(script), sourceAppBundleID: "com.test")
        let config = ClipIngestionCoordinator.Configuration(
            tier: .pro, intelligence: IntelligencePreferences())
        let ingested = try await coordinator.ingest(
            capture, configuration: config, store: store, syncEngine: sync)

        #expect(ingested.item.isSensitive)
        #expect(ingested.item.kind == .secret)
        #expect(ingested.item.expiresAt != nil)
        #expect(try await store.pendingUploads().isEmpty)

        let detected = await controller.detectedCategory(
            for: ingested.item, policy: .default, store: store)
        #expect(detected == .probablePassword)

        guard
            case .loaded(let summaries, let hash) = await controller.findingSummaries(
                for: ingested.item, policy: keyed, store: store)
        else {
            Issue.record("Expected loaded summaries")
            return
        }
        let outcome = await controller.markNotSecret(
            ingested.item,
            selectedGroupIDs: Set(summaries.map(\.id)),
            expectedContentHash: hash,
            policy: keyed,
            store: store,
            syncEngine: sync)
        guard case .demoted(let updated, _, let exception) = outcome else {
            Issue.record("Expected .demoted, got \(outcome)")
            return
        }
        var updatedPolicy = keyed
        updatedPolicy.allow(try #require(exception))

        #expect(!updated.isSensitive && updated.expiresAt == nil && updated.kind == .code)
        #expect(updated.preview.hasPrefix("#!/usr/bin/env bash"))
        #expect(try await store.pendingUploads().map(\.item.id) == [updated.id])
        let enqueued = await sync.enqueued
        #expect(enqueued.last?.id == updated.id && enqueued.last?.isSensitive == false)

        var nextIntelligence = IntelligencePreferences()
        nextIntelligence.secretDetection = updatedPolicy
        let editedCapture = PasteboardCapture(
            payload: .text(script + "\necho 'second run'\n"), sourceAppBundleID: "com.test")
        let second = try await coordinator.ingest(
            editedCapture, configuration: .init(tier: .pro, intelligence: nextIntelligence),
            store: store, syncEngine: sync)
        #expect(!second.item.isSensitive && second.item.kind == .code)
    }

    @Test("Demoting a false-positive card flips kind to text and keeps future copies unmasked")
    func demotesFalsePositiveCard() async throws {
        let store = try makeStore()
        let sync = RecordingSyncEngine()
        let coordinator = ClipIngestionCoordinator()
        let controller = ClipSecretDemotionController()

        let text = "4111 1111 1111 1111"
        let capture = PasteboardCapture(payload: .text(text), sourceAppBundleID: "com.test")
        let config = ClipIngestionCoordinator.Configuration(
            tier: .pro, intelligence: IntelligencePreferences())
        let ingested = try await coordinator.ingest(
            capture, configuration: config, store: store, syncEngine: sync)
        #expect(ingested.item.isSensitive)
        #expect(ingested.item.kind == .creditCard)

        guard
            case .loaded(let summaries, let hash) = await controller.findingSummaries(
                for: ingested.item, policy: keyed, store: store)
        else {
            Issue.record("Expected loaded summaries")
            return
        }
        let outcome = await controller.markNotSecret(
            ingested.item,
            selectedGroupIDs: Set(summaries.map(\.id)),
            expectedContentHash: hash,
            policy: keyed,
            store: store,
            syncEngine: sync)
        guard case .demoted(let updated, _, let exception) = outcome else {
            Issue.record("Expected .demoted, got \(outcome)")
            return
        }
        var updatedPolicy = keyed
        updatedPolicy.allow(try #require(exception))

        #expect(!updated.isSensitive)
        #expect(updated.kind == .text)
        #expect(!ClipSafePresentation.requiresMasking(updated))
        #expect(updated.preview == text)

        // Re-ingesting with the updated policy stays plain text and unmasked.
        let (rebuilt, _) = ClipItemFactory.make(
            from: capture,
            classifier: RuleClassifier(),
            detector: SensitiveDataDetector(),
            sensitiveLifetime: 600,
            detectSecrets: true,
            secretPolicy: updatedPolicy,
            sourceDeviceName: nil)
        #expect(!rebuilt.isSensitive)
        #expect(rebuilt.kind == .text)
        #expect(rebuilt.preview == text)

        // The same card with other separators is the same allowed card.
        let (dashed, _) = ClipItemFactory.make(
            from: PasteboardCapture(payload: .text("4111-1111-1111-1111"), sourceAppBundleID: nil),
            classifier: RuleClassifier(),
            detector: SensitiveDataDetector(),
            sensitiveLifetime: 600,
            detectSecrets: true,
            secretPolicy: updatedPolicy,
            sourceDeviceName: nil)
        #expect(!dashed.isSensitive)
        #expect(dashed.kind == .text)
    }

    @Test("Demoting a private key remembers only its full text, never the shared header")
    func demotedKeyDoesNotAllowOtherKeys() async throws {
        let store = try makeStore()
        let sync = RecordingSyncEngine()
        let coordinator = ClipIngestionCoordinator()
        let controller = ClipSecretDemotionController()
        let header = "-----BEGIN PRIV" + "ATE KEY-----\n"
        let footer = "\n-----END PRIV" + "ATE KEY-----"
        let config = ClipIngestionCoordinator.Configuration(
            tier: .pro, intelligence: IntelligencePreferences())
        let ingested = try await coordinator.ingest(
            PasteboardCapture(
                payload: .text(header + "MIIEvAIBADANBgkqhkiG9w0BAQEFAASC" + footer),
                sourceAppBundleID: "com.test"),
            configuration: config, store: store, syncEngine: sync)

        guard
            case .loaded(let summaries, let hash) = await controller.findingSummaries(
                for: ingested.item, policy: keyed, store: store)
        else {
            Issue.record("Expected loaded summaries")
            return
        }
        let outcome = await controller.markNotSecret(
            ingested.item,
            selectedGroupIDs: Set(summaries.map(\.id)),
            expectedContentHash: hash,
            policy: keyed,
            store: store,
            syncEngine: sync)
        guard case .demoted(_, _, let exception) = outcome else {
            Issue.record("Expected .demoted, got \(outcome)")
            return
        }
        #expect(try #require(exception).fragmentHashes.isEmpty)
    }

    @Test("Without a Keychain key a clip is demoted but nothing is remembered")
    func demotionWithoutKeyRemembersNothing() async throws {
        let store = try makeStore()
        let sync = RecordingSyncEngine()
        let ingested = try await ClipIngestionCoordinator().ingest(
            PasteboardCapture(payload: .text("DB_PASSWORD=Sup3r$ecret!"), sourceAppBundleID: nil),
            configuration: .init(tier: .pro, intelligence: IntelligencePreferences()),
            store: store, syncEngine: sync)
        let controller = ClipSecretDemotionController()
        guard
            case .loaded(let summaries, let hash) = await controller.findingSummaries(
                for: ingested.item, policy: .default, store: store)
        else {
            Issue.record("Expected loaded summaries")
            return
        }
        let outcome = await controller.markNotSecret(
            ingested.item,
            selectedGroupIDs: Set(summaries.map(\.id)),
            expectedContentHash: hash,
            policy: .default,
            store: store,
            syncEngine: sync)
        guard case .demoted(let updated, _, let exception) = outcome else {
            Issue.record("Expected .demoted, got \(outcome)")
            return
        }
        #expect(!updated.isSensitive)
        #expect(exception == nil)
    }

    @Test("Mark as secret reverts a demoted clip, retracts it from sync, and forgets the exception")
    func markSecretRevertsDemotion() async throws {
        let store = try makeStore()
        let sync = RecordingSyncEngine()
        let coordinator = ClipIngestionCoordinator()
        let controller = ClipSecretDemotionController()
        let capture = PasteboardCapture(
            payload: .text("DB_PASSWORD=Sup3r$ecret!"), sourceAppBundleID: "com.test")
        let ingested = try await coordinator.ingest(
            capture, configuration: .init(tier: .pro, intelligence: IntelligencePreferences()),
            store: store, syncEngine: sync)
        guard
            case .loaded(let summaries, let hash) = await controller.findingSummaries(
                for: ingested.item, policy: keyed, store: store),
            case .demoted(let demoted, _, let exception) = await controller.markNotSecret(
                ingested.item,
                selectedGroupIDs: Set(summaries.map(\.id)),
                expectedContentHash: hash,
                policy: keyed,
                store: store,
                syncEngine: sync)
        else {
            Issue.record("Expected .demoted")
            return
        }
        var policy = keyed
        policy.allow(try #require(exception))
        #expect(policy.wasDemoted(clipID: demoted.id))

        let now = Date()
        let outcome = await controller.markSecret(
            demoted, policy: policy, store: store, syncEngine: sync, sensitiveLifetime: 600,
            now: now)
        guard case .marked(let marked, let text) = outcome else {
            Issue.record("Expected .marked, got \(outcome)")
            return
        }
        policy.revoke(clipID: marked.id, fullText: text)

        #expect(marked.isSensitive)
        #expect(marked.kind == .secret)
        #expect(marked.preview != "DB_PASSWORD=Sup3r$ecret!")
        let expiry = try #require(marked.expiresAt)
        #expect(abs(expiry.timeIntervalSince(now.addingTimeInterval(600))) < 1)
        #expect(try await store.pendingUploads().isEmpty)
        #expect(await sync.deleted == [marked.id], "the synced copy must leave iCloud")
        #expect(!policy.wasDemoted(clipID: marked.id))
        #expect(policy.exceptionCount == 0)

        var intelligence = IntelligencePreferences()
        intelligence.secretDetection = policy
        let again = try await coordinator.ingest(
            PasteboardCapture(payload: .text("DB_PASSWORD=Sup3r$ecret!\n"), sourceAppBundleID: nil),
            configuration: .init(tier: .pro, intelligence: intelligence), store: store,
            syncEngine: sync)
        #expect(again.item.isSensitive, "a new copy is a secret again")

        #expect(
            await controller.markSecret(
                marked, policy: policy, store: store, syncEngine: sync, sensitiveLifetime: 600)
                == .alreadySensitive)
    }

    @Test("A card stays masked with secret detection off; only an exception unmasks it")
    func cardMaskingIgnoresDetectionToggle() throws {
        let capture = PasteboardCapture(
            payload: .text("4111 1111 1111 1111"), sourceAppBundleID: nil)
        func make(_ policy: SecretDetectionPolicy) -> ClipItem {
            ClipItemFactory.make(
                from: capture, classifier: RuleClassifier(), detector: SensitiveDataDetector(),
                sensitiveLifetime: 600, detectSecrets: false, secretPolicy: policy,
                sourceDeviceName: nil
            ).0
        }
        let masked = make(.default)
        #expect(masked.kind == .creditCard)
        #expect(ClipSafePresentation.requiresMasking(masked))

        var allowed = keyed
        allowed.allow(fullText: "4111 1111 1111 1111")
        #expect(make(allowed).kind == .text)
    }

    @Test("Demoting an already non-sensitive clip is a no-op")
    func nonSensitiveClipIsNoOp() async throws {
        let store = try makeStore()
        let sync = RecordingSyncEngine()
        let controller = ClipSecretDemotionController()

        let item = ClipItem(kind: .text, preview: "hello", contentHash: "h")
        let stored = try await store.insert(item, content: .text("hello"))
        let outcome = await controller.markNotSecret(
            stored,
            selectedGroupIDs: [],
            expectedContentHash: "h",
            policy: .default,
            store: store,
            syncEngine: sync)
        #expect(outcome == .alreadyNotSensitive)
        #expect(await sync.enqueued.isEmpty)
    }

    @Test("Demoting a sensitive URL normalizes stored contentText to match hash and preview")
    func demotingSensitiveURLNormalizesContentText() async throws {
        let store = try makeStore()
        let sync = RecordingSyncEngine()
        let coordinator = ClipIngestionCoordinator()
        let controller = ClipSecretDemotionController()
        let raw =
            "  https://admin:Sup3r$ecret123@example.com/hook?utm_source=docs&keep=1  "
        let expected = "https://admin:Sup3r$ecret123@example.com/hook?keep=1"

        let ingested = try await coordinator.ingest(
            PasteboardCapture(payload: .text(raw), sourceAppBundleID: "com.test"),
            configuration: .init(tier: .pro, intelligence: IntelligencePreferences()),
            store: store, syncEngine: sync)
        #expect(ingested.item.isSensitive)

        guard
            case .loaded(let summaries, let hash) = await controller.findingSummaries(
                for: ingested.item, policy: keyed, store: store)
        else {
            Issue.record("Expected loaded summaries")
            return
        }
        let outcome = await controller.markNotSecret(
            ingested.item,
            selectedGroupIDs: Set(summaries.map(\.id)),
            expectedContentHash: hash,
            policy: keyed,
            store: store,
            syncEngine: sync)
        guard case .demoted(let updated, let content, _) = outcome else {
            Issue.record("Expected .demoted, got \(outcome)")
            return
        }
        #expect(updated.kind == .url)
        #expect(content == .text(expected))
        #expect(try await store.content(for: updated.id) == .text(expected))
        #expect(updated.contentHash == ClipItem.hash(of: expected, kind: .url))
    }

    @Test("Demoting while a category chip is disabled still records fragment hashes")
    func demotingWithDisabledCategoryStillRecordsFragments() async throws {
        let store = try makeStore()
        let sync = RecordingSyncEngine()
        let coordinator = ClipIngestionCoordinator()
        let controller = ClipSecretDemotionController()
        let text = "DB_PASSWORD=Sup3r$ecret!"

        let ingested = try await coordinator.ingest(
            PasteboardCapture(payload: .text(text), sourceAppBundleID: "com.test"),
            configuration: .init(tier: .pro, intelligence: IntelligencePreferences()),
            store: store, syncEngine: sync)
        #expect(ingested.item.isSensitive)

        var disabledPolicy = keyed
        disabledPolicy.disabledGroups.insert(.passwords)
        guard
            case .loaded(let summaries, let hash) = await controller.findingSummaries(
                for: ingested.item, policy: disabledPolicy, store: store)
        else {
            Issue.record("Expected loaded summaries")
            return
        }
        let outcome = await controller.markNotSecret(
            ingested.item,
            selectedGroupIDs: Set(summaries.map(\.id)),
            expectedContentHash: hash,
            policy: disabledPolicy,
            store: store,
            syncEngine: sync)
        guard case .demoted(_, _, let exception?) = outcome else {
            Issue.record("Expected .demoted with exception")
            return
        }
        #expect(!exception.fragmentHashes.isEmpty)
        var reenabled = keyed
        reenabled.allow(exception)
        #expect(
            !SensitiveDataDetector().shouldConceal(
                "export DB_PASSWORD=Sup3r$ecret!", policy: reenabled))
    }
}
