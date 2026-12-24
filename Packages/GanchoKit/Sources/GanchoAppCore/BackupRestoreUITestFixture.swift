#if DEBUG
    import Foundation
    import GanchoKit

    /// A synthetic backup with two clips past the default history limit.
    public enum BackupRestoreUITestFixture {
        /// The backup to restore when a UI test asks for one on a disposable store.
        public static func requestedBackup() async -> URL? {
            let arguments = CommandLine.arguments
            guard arguments.contains("-use-temp-durable-store"),
                arguments.contains("-ui-test-restore-expired-backup")
            else { return nil }
            return try? await makeExpiredBackup()
        }

        /// Deletes the fixture; any other backup is left alone.
        public static func discard(_ url: URL) {
            let root = url.deletingLastPathComponent()
            guard root.lastPathComponent.hasPrefix("ui-restore-") else { return }
            try? FileManager.default.removeItem(at: root)
        }

        static func makeExpiredBackup(now: Date = .now) async throws -> URL {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("ui-restore-\(UUID().uuidString)", isDirectory: true)
            let backup = root.appendingPathComponent("backup.ganchoarchive", isDirectory: true)
            do {
                let source = root.appendingPathComponent("source-store", isDirectory: true)
                let store = try GRDBClipboardStore(directory: source)
                for (text, days) in [
                    ("older backup clip one", 370.0), ("older backup clip two", 370.0),
                    ("fresh backup clip", 0.01)
                ] {
                    let date = now.addingTimeInterval(-days * 86_400)
                    try await store.insert(
                        ClipItem(
                            createdAt: date, updatedAt: date, preview: text,
                            contentHash: "ui-\(text)"),
                        content: .text(text))
                }
                try await GanchoArchive.export(from: store, to: backup)
                try? FileManager.default.removeItem(at: source)
                return backup
            } catch {
                try? FileManager.default.removeItem(at: root)
                throw error
            }
        }
    }
#endif
