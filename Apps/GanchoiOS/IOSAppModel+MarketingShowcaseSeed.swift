import ClipboardCore
import Foundation
import GanchoAppCore
import GanchoDesign
import GanchoKit

/// Rich, deterministic synthetic fixtures for iOS marketing screenshots.
/// Gated behind `#if DEBUG`, `-seed-marketing-showcase`, and `-use-temp-durable-store`.
extension IOSAppModel {
    func seedMarketingShowcaseIfRequested() {
        #if DEBUG
            guard ProcessInfo.processInfo.arguments.contains("-seed-marketing-showcase"),
                ProcessInfo.processInfo.arguments.contains("-use-temp-durable-store"),
                let full
            else { return }
            Task {
                await populateMarketingShowcase(store: full)
                await refreshBoards()
                await refreshSourceApps()
                await search()
            }
        #endif
    }

    #if DEBUG
        private func populateMarketingShowcase(store: any FullClipStore) async {
            let now = Date()
            let launchBoard = await createMarketingBoard(
                store: store, name: "Launch", color: .teal, emoji: "🚀")
            let designBoard = await createMarketingBoard(
                store: store, name: "Design", color: .orange, emoji: "🎨")

            let secret = ClipItem(
                createdAt: now.addingTimeInterval(-45), kind: .secret, preview: "●●●● 7Rq8",
                contentHash: "ios-marketing-secret", sourceAppBundleID: "com.apple.Terminal",
                sourceDeviceName: "Studio Mac", isSensitive: true,
                expiresAt: now.addingTimeInterval(9 * 60))
            let codeBody = "func loadClip(id: UUID) async throws -> ClipPayload"
            let code = ClipItem(
                createdAt: now.addingTimeInterval(-120), kind: .code,
                title: "Async clip loader", preview: codeBody, contentHash: "ios-marketing-code",
                sourceAppBundleID: "com.apple.dt.Xcode", sourceDeviceName: "Studio Mac")
            let color = ClipItem(
                createdAt: now.addingTimeInterval(-360), kind: .color, title: "Ocean Teal",
                preview: "#0B7A6F", contentHash: "ios-marketing-color",
                sourceAppBundleID: "com.figma.Desktop", sourceDeviceName: "Studio Mac")
            let linkURL = "https://docs.gancho.app/guides/paste-stack"
            let link = ClipItem(
                createdAt: now.addingTimeInterval(-840), kind: .url,
                title: "Paste Stack shortcuts", preview: linkURL, contentHash: "ios-marketing-link",
                sourceAppBundleID: "com.apple.mobilesafari")
            let jsonBody = #"{"app":"gancho","version":"0.12.0","encrypted":true}"#
            let json = ClipItem(
                createdAt: now.addingTimeInterval(-2_100), kind: .json,
                title: "Release webhook payload", preview: jsonBody,
                contentHash: "ios-marketing-json", sourceAppBundleID: "com.apple.Terminal",
                sourceDeviceName: "Studio Mac")
            let noteBody = "Ship v0.12 marketing captures, verify notarized DMG"
            let note = ClipItem(
                createdAt: now.addingTimeInterval(-5_400), title: "Release checklist",
                preview: noteBody, contentHash: "ios-marketing-note",
                sourceAppBundleID: "com.apple.Notes", isPinned: true)

            let rows: [(ClipItem, String, UUID?)] = [
                (secret, "synthetic-ios-marketing-token-7Rq8", nil),
                (code, codeBody, launchBoard),
                (color, "#0B7A6F", designBoard),
                (link, linkURL, launchBoard),
                (json, jsonBody, nil),
                (note, noteBody, launchBoard)
            ]
            for (item, body, boardID) in rows {
                _ = try? await store.insert(item, content: .text(body))
                if let boardID { try? await store.assign(clipID: item.id, toBoard: boardID) }
            }
            try? await store.promoteToSnippet(id: note.id, title: "Release checklist")
            try? await store.setKeyword(id: note.id, keyword: ";release")
        }

        private func createMarketingBoard(
            store: any FullClipStore, name: String, color: BoardIdentityColor, emoji: String
        ) async -> UUID? {
            guard let board = try? await store.createPinboard(name: name, sfSymbol: "square.stack")
            else { return nil }
            try? await store.updateBoardIdentity(
                id: board.id, colorHex: color.rawValue, emoji: emoji)
            return board.id
        }
    #endif
}
