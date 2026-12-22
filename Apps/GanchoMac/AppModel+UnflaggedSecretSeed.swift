import Foundation
import GanchoKit

extension AppModel {
    /// `-seed-unflagged-secret`: a snippet that holds a synthetic secret without
    /// the flag, the way `gancho save --allow-secret` stores one, and a merged
    /// clip whose second part is that secret.
    func seedUnflaggedSecretIfRequested() -> Task<Void, Never>? {
        #if DEBUG
            guard CommandLine.arguments.contains("-seed-unflagged-secret"),
                CommandLine.arguments.contains("-use-temp-durable-store"), let fullStore
            else { return nil }
            return Task {
                let body = "Synthetic-4Q2vT9!"
                let item = ClipItem(
                    title: "Seed token", preview: "Seed token",
                    contentHash: ClipItem.hash(of: body, kind: .text))
                _ = try? await fullStore.insert(item, content: .text(body))
                try? await fullStore.promoteToSnippet(id: item.id, title: "Seed token")
                try? await fullStore.setKeyword(id: item.id, keyword: "token")
                guard
                    let (text, parts) = ClipParts.join(["Deploy notes", body], separator: .newline)
                else { return }
                var merged = ClipItem(
                    preview: "Deploy notes", contentHash: ClipItem.hash(of: text, kind: .text))
                merged.parts = parts
                _ = try? await fullStore.insert(merged, content: .text(text))
            }
        #else
            return nil
        #endif
    }
}
