import Foundation
import GanchoKit

extension AppModel {
    /// UI-test hook: seeds a URL, file reference, local path text, plain prose,
    /// and a sensitive clip so QuickOpenActionsUITests can verify conditional
    /// action visibility in ⌘K and Detached Peek.
    func seedQuickOpenClipsIfRequested() -> Task<Void, Never>? {
        #if DEBUG
            guard CommandLine.arguments.contains("-seed-quick-open-clips"),
                CommandLine.arguments.contains("-use-temp-durable-store"), let fullStore
            else { return nil }
            return Task {
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "gancho-quick-open-ui-test", directoryHint: .isDirectory)
                try? FileManager.default.removeItem(at: directory)
                try? FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true)
                let fileURL = directory.appending(path: "notes.txt")
                try? Data("quick open fixture".utf8).write(to: fileURL)

                let now = Date()
                let urlText = "https://example.com/docs/quick-open"
                let urlItem = ClipItem(
                    createdAt: now, kind: .url, title: "Docs link",
                    preview: urlText, contentHash: "qo-url")
                let fileRefItem = ClipItem(
                    createdAt: now.addingTimeInterval(-10), kind: .fileReference,
                    title: "Notes file", preview: "notes.txt", contentHash: "qo-fileref")
                let pathText = fileURL.path(percentEncoded: false)
                let pathItem = ClipItem(
                    createdAt: now.addingTimeInterval(-20), kind: .text,
                    preview: pathText, contentHash: "qo-path")
                let proseItem = ClipItem(
                    createdAt: now.addingTimeInterval(-30), kind: .text,
                    preview: "Plain prose UI/UX note", contentHash: "qo-prose")
                let secretItem = ClipItem(
                    createdAt: now.addingTimeInterval(-40), kind: .url,
                    preview: "https://secret.example.com/token", contentHash: "qo-secret",
                    isSensitive: true)

                _ = try? await fullStore.insert(urlItem, content: .text(urlText))
                _ = try? await fullStore.insert(fileRefItem, content: .fileReferences([pathText]))
                _ = try? await fullStore.insert(pathItem, content: .text(pathText))
                _ = try? await fullStore.insert(proseItem, content: .text(proseItem.preview))
                _ = try? await fullStore.insert(secretItem, content: .text(secretItem.preview))
                await refreshRecents()
            }
        #else
            return nil
        #endif
    }
}
