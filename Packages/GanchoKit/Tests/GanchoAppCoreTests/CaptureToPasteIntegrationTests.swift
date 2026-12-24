import ClipboardCore
import Foundation
import GanchoKit
import Testing

@testable import GanchoAppCore

#if canImport(AppKit)
    import AppKit
#elseif canImport(UIKit)
    import UIKit
#endif

/// The path a copy really takes, with no fakes between the layers: a capture
/// is mapped and stored by the ingestion coordinator in a real encrypted-layout
/// store, found again by search, and read back as the content paste delivers.
@Suite("Capture to paste — the layers together")
struct CaptureToPasteIntegrationTests {
    private let coordinator = ClipIngestionCoordinator()
    private let configuration = ClipIngestionCoordinator.Configuration(
        tier: .free, intelligence: .init(), sourceDeviceName: "Test Mac")

    private func withStore(
        _ body: (GRDBClipboardStore) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("capture-to-paste-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(try GRDBClipboardStore(directory: directory))
    }

    private func ingest(
        _ capture: PasteboardCapture, into store: GRDBClipboardStore
    ) async throws -> ClipIngestionCoordinator.Outcome {
        try await coordinator.ingest(
            capture, configuration: configuration, store: store, syncEngine: NoopSyncEngine())
    }

    @Test("A copy is stored once, found by its words, and read back exactly")
    func textRoundTrip() async throws {
        try await withStore { store in
            let text = "Invoice 2291 is due on Friday"
            let first = try await ingest(
                PasteboardCapture(text: text, sourceAppBundleID: "com.example.mail"), into: store)
            let again = try await ingest(PasteboardCapture(text: text), into: store)

            #expect(first.isNew)
            #expect(!again.isNew, "the same copy moves the row up instead of adding one")
            #expect(again.item.id == first.item.id)
            #expect(try await store.count() == 1)

            let hits = try await store.search(ClipSearchQuery(text: "invoice friday"))
            #expect(hits.map(\.id) == [first.item.id])
            #expect(hits.first?.sourceAppBundleID == "com.example.mail")
            #expect(hits.first?.sourceDeviceName == "Test Mac")
            #expect(try await store.content(for: first.item.id) == .text(text))
        }
    }

    @Test("A copied secret is masked in the list, expiring, and still pastes its real value")
    func secretRoundTrip() async throws {
        try await withStore { store in
            let secret = "OPENAI_API_KEY=sk-abcdefghijklmnopqrstuvwxyz123456"
            let outcome = try await ingest(PasteboardCapture(text: secret), into: store)

            let row = try #require(try await store.item(id: outcome.item.id))
            #expect(row.isSensitive)
            #expect(!row.preview.contains("sk-abcdefghijklmnopqrstuvwxyz123456"))
            let lifetime = try #require(row.expiresAt).timeIntervalSince(row.createdAt)
            #expect(abs(lifetime - configuration.sensitiveLifetime) < 5)
            #expect(try await store.pendingUploadCount() == 0, "a secret never queues for sync")
            #expect(try await store.content(for: row.id) == .text(secret))
        }
    }

    @Test("A rich copy keeps its formatting in the store and gives plain paste its words")
    func richTextRoundTrip() async throws {
        try await withStore { store in
            let attributed = NSAttributedString(string: "Quarterly plan")
            let rtf = try attributed.data(
                from: NSRange(location: 0, length: attributed.length),
                documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
            let outcome = try await ingest(
                PasteboardCapture(payload: .richText(rtf: rtf, plainText: "Quarterly plan")),
                into: store)

            let content = try #require(try await store.content(for: outcome.item.id))
            #expect(content == .binary(data: rtf, typeIdentifier: RichText.typeIdentifier))
            #expect(content.plainText == "Quarterly plan")
            #expect(outcome.item.preview.contains("Quarterly plan"))
        }
    }

    #if os(macOS)
        @Test("Pasting a stored clip delivers the stored content and credits the target app")
        @MainActor
        func pasteDeliversStoredContent() async throws {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("capture-to-paste-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = try GRDBClipboardStore(directory: directory)
            let outcome = try await ingest(PasteboardCapture(text: "ship it"), into: store)
            var pasted: [ClipContent] = []
            var credited: [String?] = []
            let workflow = PasteBackWorkflow(
                effects: .init(
                    hidePanel: {}, waitForFocusToReturn: {}, currentTarget: { nil },
                    paste: { content, _ in
                        pasted.append(content)
                        return .pasted
                    },
                    noticeCopyOnly: {}, noticeSwitchedApps: {}, noticeSecretNotPasted: {}))

            let delivery = await workflow.deliver(
                try await store.content(for: outcome.item.id), asPlainText: false,
                intendedTarget: "com.example.editor",
                recordReuse: { credited.append($0) })

            #expect(delivery == .delivered(.pasted))
            #expect(pasted == [.text("ship it")])
            #expect(credited == ["com.example.editor"])
        }
    #endif
}
