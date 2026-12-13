import Foundation
import GanchoKit

/// Injectable CLI write helpers so `GanchoCLITests` can prove that store
/// mutations emit the inter-process signal only after the write commits.
enum CLIMutations {
    static func saveSnippet(
        in store: GRDBClipboardStore,
        title: String,
        text: String,
        language: String?,
        signal: @Sendable () -> Void = { StoreChangeSignal.post() }
    ) async throws -> ClipItem {
        let saved = try await store.saveSnippet(title: title, text: text, language: language)
        signal()
        return saved
    }

    static func setPinned(
        in store: GRDBClipboardStore,
        id: UUID,
        pinned: Bool,
        signal: @Sendable () -> Void = { StoreChangeSignal.post() }
    ) async throws {
        try await store.setPinned(id: id, pinned)
        signal()
    }
}
