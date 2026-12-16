import ClipboardCore
import Foundation
import GanchoAI
import GanchoKit
import Testing

@testable import GanchoAppCore

private actor RecordingSyncEngine: SyncEngine {
    private(set) var enqueued: [ClipItem] = []

    func start() async throws {}
    func stop() async {}
    func enqueue(_ items: [ClipItem]) async { enqueued.append(contentsOf: items) }
    func enqueueDeletion(ids: [UUID]) async {}
    func enqueue(boards: [Pinboard]) async {}
    func enqueueBoardDeletion(ids: [UUID]) async {}
}

@Suite("ClipSecretDemotionController — Not a secret workflow")
struct ClipSecretDemotionTests {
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

        let outcome = await controller.markNotSecret(
            ingested.item, policy: .default, store: store, syncEngine: sync)
        guard case .demoted(let updated, _, let exception) = outcome else {
            Issue.record("Expected .demoted, got \(outcome)")
            return
        }
        var updatedPolicy = SecretDetectionPolicy.default
        updatedPolicy.allow(exception)

        #expect(!updated.isSensitive)
        #expect(updated.expiresAt == nil)
        #expect(updated.kind == .code)
        #expect(updated.preview.hasPrefix("#!/usr/bin/env bash"))

        // Sync now sees the clip as a pending upload and received the enqueue call.
        let pending = try await store.pendingUploads()
        #expect(pending.map(\.item.id) == [updated.id])
        let enqueued = await sync.enqueued
        #expect(enqueued.last?.id == updated.id)
        #expect(enqueued.last?.isSensitive == false)

        // Future copies (same or edited script carrying the same fragment) stay non-secret.
        var nextIntelligence = IntelligencePreferences()
        nextIntelligence.secretDetection = updatedPolicy
        let editedCapture = PasteboardCapture(
            payload: .text(script + "\necho 'second run'\n"), sourceAppBundleID: "com.test")
        let nextConfig = ClipIngestionCoordinator.Configuration(
            tier: .pro, intelligence: nextIntelligence)
        let second = try await coordinator.ingest(
            editedCapture, configuration: nextConfig, store: store, syncEngine: sync)
        #expect(!second.item.isSensitive)
        #expect(second.item.kind == .code)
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

        let outcome = await controller.markNotSecret(
            ingested.item, policy: .default, store: store, syncEngine: sync)
        guard case .demoted(let updated, _, let exception) = outcome else {
            Issue.record("Expected .demoted, got \(outcome)")
            return
        }
        var updatedPolicy = SecretDetectionPolicy.default
        updatedPolicy.allow(exception)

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

        let outcome = await controller.markNotSecret(
            ingested.item, policy: .default, store: store, syncEngine: sync)
        guard case .demoted(_, _, let exception) = outcome else {
            Issue.record("Expected .demoted, got \(outcome)")
            return
        }
        #expect(exception.fragmentHashes.isEmpty)
    }

    @Test("Demoting an already non-sensitive clip is a no-op")
    func nonSensitiveClipIsNoOp() async throws {
        let store = try makeStore()
        let sync = RecordingSyncEngine()
        let controller = ClipSecretDemotionController()

        let item = ClipItem(kind: .text, preview: "hello", contentHash: "h")
        let stored = try await store.insert(item, content: .text("hello"))
        let outcome = await controller.markNotSecret(
            stored, policy: .default, store: store, syncEngine: sync)
        #expect(outcome == .alreadyNotSensitive)
        #expect(await sync.enqueued.isEmpty)
    }
}
