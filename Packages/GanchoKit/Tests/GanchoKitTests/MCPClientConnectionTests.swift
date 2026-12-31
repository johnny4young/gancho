import Foundation
import Testing

@testable import GanchoKit

@Suite("Connecting an MCP client")
final class MCPClientConnectionTests {
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("gancho-connect-\(UUID().uuidString)", isDirectory: true)
    private let board = Pinboard(id: UUID(), name: "Docs", sfSymbol: "folder")
    private let now = Date(timeIntervalSince1970: 100_000)
    private var store: URL { directory.appendingPathComponent("store", isDirectory: true) }
    private var file: URL { directory.appendingPathComponent("mcp.json") }

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private func connect(
        scope: MCPAccessScope = .metadata, after: TimeInterval = 0, file: URL? = nil
    ) throws -> MCPClientConnection.Result {
        try MCPClientConnection(client: .cursor, board: board, scope: scope, lifetime: 3_600)
            .connect(
                configURL: file ?? self.file, command: "/usr/local/bin/gancho",
                storeDirectory: store,
                now: now.addingTimeInterval(after))
    }

    private func servers() throws -> [String: [String: Any]] {
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        return try #require(root?["mcpServers"] as? [String: [String: Any]])
    }

    private func backups() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.contains("backup") }
    }

    @Test("It keeps the rest of the file and saves the previous version")
    func keepsTheRest() throws {
        let original = """
            {"theme":"dark","mcpServers":{"other":{"command":"/bin/ls"},\
            "gancho":{"command":"/old","env":{"A":"1"},"disabled":false}}}
            """
        try Data(original.utf8).write(to: file)

        let result = try connect()

        let written = try servers()
        #expect(written["other"]?["command"] as? String == "/bin/ls")
        #expect(written["gancho"]?["command"] as? String == "/usr/local/bin/gancho")
        #expect(
            written["gancho"]?["args"] as? [String] == [
                "mcp", "--grant", result.grant.id.uuidString
            ])
        #expect(written["gancho"]?["disabled"] as? Bool == false)
        // The server must open the same store the grant was saved in.
        #expect(
            written["gancho"]?["env"] as? [String: String]
                == ["A": "1", "GANCHO_STORE_DIR": store.path])
        let backup = try #require(result.backup)
        #expect(try String(contentsOf: backup, encoding: .utf8) == original)
        #expect(MCPServerConfig.load(fromStoreDirectory: store).isEnabled)
    }

    @Test("Connecting again extends the same grant and leaves the file alone")
    func repeatIsStable() throws {
        let first = try connect()
        let second = try connect(after: 600)

        #expect(second.grant.id == first.grant.id)
        #expect(second.grant.expiresAt == now.addingTimeInterval(4_200))
        #expect(second.config.grants.count == 1)
        #expect(try backups().isEmpty)
    }

    @Test("Connecting with other access revokes the grant the file used before")
    func replacedGrantIsRevoked() throws {
        let first = try connect(scope: .all)
        let second = try connect(after: 60)

        #expect(second.config.resolveGrant(id: first.grant.id, at: now) != .active(first.grant))
        #expect(second.config.grants.count(where: { $0.revokedAt == nil }) == 1)
        #expect(second.config == MCPServerConfig.load(fromStoreDirectory: store))
    }

    @Test("Two files never share a grant, so changing one leaves the other working")
    func filesAreIndependent() throws {
        _ = try connect()
        let project = try connect(file: directory.appendingPathComponent("project.json"))
        let changed = try connect(scope: .all, after: 60)
        #expect(
            changed.config.resolveGrant(id: project.grant.id, at: now) == .active(project.grant))
    }

    @Test("Connecting twice in one second keeps only the backup from before the last write")
    func backupsKeepOnlyLatest() throws {
        try Data("{}".utf8).write(to: file)
        let first = try connect()
        let afterFirst = try Data(contentsOf: file)
        let second = try connect(scope: .all)
        let latestBackup = try #require(second.backup)
        #expect(first.backup != nil)
        #expect(try backups() == [latestBackup.lastPathComponent])
        #expect(try Data(contentsOf: latestBackup) == afterFirst)
    }

    @Test("When the grant can't be saved, the client's file goes back to how it was")
    func saveFailureRestoresTheFile() throws {
        let first = try connect()
        let before = try Data(contentsOf: file)
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: store.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: store.path) }

        #expect(throws: (any Error).self) { try connect(scope: .all, after: 60) }
        #expect(try Data(contentsOf: file) == before)
        #expect(try backups().isEmpty, "rollback must remove the orphaned backup file")
        #expect(MCPServerConfig.load(fromStoreDirectory: store) == first.config)
    }

    @Test("When the file can't be put back either, its backup is kept")
    func failedRestoreKeepsTheBackup() throws {
        _ = try connect()
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: store.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: store.path) }
        struct RestoreFailed: Error {}

        #expect(throws: (any Error).self) {
            try MCPClientConnection(client: .cursor, board: board, scope: .all, lifetime: 3_600)
                .connect(
                    configURL: file, command: "/usr/local/bin/gancho", storeDirectory: store,
                    now: now.addingTimeInterval(60), restore: { _, _ in throw RestoreFailed() })
        }
        #expect(try backups().count == 1)
    }

    @Test("A reviewed-selection grant with clipIDs is never reused in place as a board grant")
    func reviewedSelectionGrantIsNotReused() throws {
        let reviewed = MCPClientGrant(
            clientName: MCPClientKind.cursor.displayName,
            scope: .metadata,
            accessMode: .readOnly,
            contextPack: MCPContextPack(
                name: board.name, boardID: board.id, boardName: board.name,
                clipIDs: [UUID()], timeScope: .lastWeek),
            createdAt: now,
            expiresAt: now.addingTimeInterval(3_600))
        try MCPServerConfig.update(in: store) { config in
            config.isEnabled = true
            config.grants = [reviewed]
        }
        let entry = MCPClientEntry(
            command: "/usr/local/bin/gancho", grant: reviewed.id.uuidString, storeDirectory: store)
        _ = try MCPClientConfigFile.write(entry, client: .cursor, to: file, now: now)

        let result = try connect(scope: .metadata, after: 60)
        #expect(result.grant.id != reviewed.id)
        let savedReviewed = try #require(result.config.grants.first { $0.id == reviewed.id })
        #expect(savedReviewed.revokedAt != nil)
        #expect(result.grant.contextPack?.clipIDs.isEmpty == true)
    }

    @Test(
        "A file that isn't the expected JSON is left alone and no access is granted",
        arguments: ["{ not json", "[1]", #"{"mcpServers":["x"]}"#])
    func unexpectedFile(text: String) throws {
        try Data(text.utf8).write(to: file)
        #expect(throws: MCPClientConfigError.unexpectedFormat) { try connect() }
        #expect(try String(contentsOf: file, encoding: .utf8) == text)
        #expect(MCPServerConfig.load(fromStoreDirectory: store) == MCPServerConfig())
    }

    @Test("When the file can't be written, the grant and the server go back to how they were")
    func writeFailureRollsBack() throws {
        // The parent of the client's file is a plain file, so nothing can be created there.
        let blocker = directory.appendingPathComponent("blocker")
        try Data().write(to: blocker)
        let blocked = blocker.appendingPathComponent("mcp.json")
        let connection = MCPClientConnection(client: .cursor, board: board, lifetime: 3_600)
        func attempt() {
            #expect(throws: (any Error).self) {
                try connection.connect(
                    configURL: blocked, command: "/usr/local/bin/gancho", storeDirectory: store,
                    now: now.addingTimeInterval(600))
            }
        }

        attempt()
        #expect(MCPServerConfig.load(fromStoreDirectory: store) == MCPServerConfig())

        let existing = try connect()
        attempt()
        #expect(MCPServerConfig.load(fromStoreDirectory: store) == existing.config)
    }

    @Test("A linked file stays a link, and a link to nothing is not replaced")
    func links() throws {
        let target = directory.appendingPathComponent("dotfiles.json")
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        #expect(throws: MCPClientConfigError.unexpectedFormat) { try connect() }

        try Data("\n".utf8).write(to: target)
        _ = try connect()
        #expect(
            try FileManager.default.destinationOfSymbolicLink(atPath: file.path) == target.path)
        #expect(try servers()["gancho"] != nil)
    }

    @Test("Claude Code gets one command that a shell reads back unchanged")
    func claudeCodeCommand() {
        let entry = MCPClientEntry(
            command: "/Applications/My Gancho.app/gancho-cli", grant: "ID",
            storeDirectory: SharedStorageLocation.macAppStoreDirectory)
        #expect(
            entry.setupCommand(for: .claudeCode)
                == "claude mcp remove --scope user gancho 2>/dev/null; "
                + "claude mcp add --scope user gancho -- "
                + "'/Applications/My Gancho.app/gancho-cli' mcp --grant ID")
    }

    @Test("Only board access can be renewed")
    func renewal() {
        func grant(_ pack: MCPContextPack, revokedAt: Date? = nil) -> MCPClientGrant {
            MCPClientGrant(clientName: "Cursor", contextPack: pack, revokedAt: revokedAt)
        }
        let boardPack = MCPContextPack(name: "Docs", boardID: board.id)
        #expect(grant(boardPack).canRenew)
        #expect(!grant(boardPack, revokedAt: now).canRenew)
        #expect(!grant(MCPContextPack(name: "Reviewed", clipIDs: [UUID()])).canRenew)
    }
}
