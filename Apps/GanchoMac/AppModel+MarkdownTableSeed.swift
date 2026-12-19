import ClipboardCore
import Foundation
import GanchoKit

extension AppModel {
    /// UI-test hook: one synthetic GFM Markdown table clip in a throwaway store.
    func seedMarkdownTableIfRequested() -> Task<Void, Never>? {
        #if DEBUG
            guard CommandLine.arguments.contains("-seed-markdown-table"),
                CommandLine.arguments.contains("-use-temp-durable-store"),
                let fullStore,
                let id = UUID(uuidString: "00000000-0000-4000-8000-000000000106")
            else { return nil }
            let markdown = """
                Release summary:

                | Service | Latency | Region | Status | Notes |
                | :--- | ---: | :---: | --- | --- |
                | **Auth** | 12 ms | us-east | Ready | Handles `a \\| b` |
                | Search | 28 ms | eu-west | Ready | Indexed |
                """
            return Task {
                let item = ClipItem(
                    id: id, title: "Service matrix",
                    preview: "| Service | Latency | Region | Status | Notes |",
                    contentHash: "mac-ui-markdown-table")
                _ = try? await fullStore.insert(item, content: .text(markdown))
                await refreshRecents()
            }
        #else
            return nil
        #endif
    }
}
