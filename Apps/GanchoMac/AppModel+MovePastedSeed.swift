import Foundation
import GanchoKit

extension AppModel {
    /// UI-test hook: one today clip and one older clip to verify capture vs.
    /// last-paste ordering when "Move pasted item to top" is toggled.
    func seedMovePastedClipsIfRequested() -> Task<Void, Never>? {
        #if DEBUG
            guard CommandLine.arguments.contains("-seed-move-pasted-clips"),
                CommandLine.arguments.contains("-use-temp-durable-store"), let fullStore
            else { return nil }
            return Task {
                let now = Date()
                let twoDaysAgo = now.addingTimeInterval(-2 * 86_400)
                let older = ClipItem(
                    createdAt: twoDaysAgo, updatedAt: twoDaysAgo,
                    preview: "Older archive note", contentHash: "move-pasted-older")
                let newer = ClipItem(
                    createdAt: now, updatedAt: now,
                    preview: "Fresh today clip", contentHash: "move-pasted-newer")
                _ = try? await fullStore.insert(older, content: .text(older.preview))
                _ = try? await fullStore.insert(newer, content: .text(newer.preview))
                await refreshRecents()
            }
        #else
            return nil
        #endif
    }
}
