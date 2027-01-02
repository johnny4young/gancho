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
        _ client: MCPClientKind = .cursor, scope: MCPAccessScope = .metadata,
        after: TimeInterval = 0, file: URL? = nil
    ) throws -> MCPClientConnection.Result {
        try MCPClientConnection(client: client, board: board, scope: scope, lifetime: 3_600)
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

        let reformatted = try String(contentsOf: file, encoding: .utf8)
            .filter { !$0.isWhitespace }
        try Data(reformatted.utf8).write(to: file)
        #expect(try connect(after: 900).backup == nil)
        #expect(try String(contentsOf: file, encoding: .utf8) == reformatted)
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

    @Test("Only the entry's own text changes")
    func otherTextIsUntouched() throws {
        let before = """
            {
            \t"zoom": 0.7, "$schema": "https:\\/\\/a.b",
            \t"mcpServers": {
            \t\t"other": { "env": {"KEY": "$TOKEN", "a": "}\\""}, "command": "/bin/ls" }
            \t},
            \t"alpha": [1.0, {"mcpServers": {}}]
            }
            """
        try Data(before.utf8).write(to: file)
        let first = try connect(.geminiCLI)
        let second = try connect(.geminiCLI, scope: .all, after: 60)

        #expect(first.grant.id != second.grant.id)
        let entry = """
            ,
            \t\t"gancho" : {
            \t\t  "args" : [
            \t\t    "mcp",
            \t\t    "--grant",
            \t\t    "\(second.grant.id.uuidString)"
            \t\t  ],
            \t\t  "command" : "/usr/local/bin/gancho",
            \t\t  "env" : {
            \t\t    "GANCHO_STORE_DIR" : "\(store.path)"
            \t\t  }
            \t\t}
            \t},
            \t"alpha"
            """
        #expect(
            try String(contentsOf: file, encoding: .utf8)
                == before.replacingOccurrences(of: "\n\t},\n\t\"alpha\"", with: entry))
    }

    @Test(
        "The entry is added wherever the file has no servers yet",
        arguments: [
            "", "{}", "{ \n}", #"{"a":"b"}"#, #"{"mcpServers":{}}"#,
            #"{"a":[{}],"mcpServers": { }, "z":1}"#,
            #"{"mcp\u0053ervers":{"gancho":{}}}"#, "\u{FEFF}{\"a\":1}"
        ])
    func entryIsAdded(text: String) throws {
        try Data(text.utf8).write(to: file)
        _ = try connect()
        #expect(try servers()["gancho"]?["command"] as? String == "/usr/local/bin/gancho")
    }

    @Test("Copilot's format gets a type, and every tool unless the person chose them")
    func copilotFormat() throws {
        _ = try connect(.vscode)
        #expect(try servers()["gancho"]?["type"] as? String == "stdio")
        #expect(try servers()["gancho"]?["tools"] as? [String] == ["*"])

        try Data(#"{"mcpServers":{"gancho":{"tools":["search_clips"]}}}"#.utf8).write(to: file)
        _ = try connect(.vscode)
        #expect(try servers()["gancho"]?["tools"] as? [String] == ["search_clips"])
    }

    @Test("Each client's own variable moves its file")
    func configLocations() {
        let home = URL(fileURLWithPath: "/home", isDirectory: true)
        let moved = ["GEMINI_CLI_HOME": "/g", "COPILOT_HOME": "/c"]
        func path(_ client: MCPClientKind, _ environment: [String: String]) -> String? {
            client.configURL(homeDirectory: home, environment: environment)?.path
        }
        #expect(path(.geminiCLI, [:]) == "/home/.gemini/settings.json")
        #expect(path(.geminiCLI, moved) == "/g/.gemini/settings.json")
        #expect(path(.vscode, ["COPILOT_HOME": ""]) == "/home/.copilot/mcp-config.json")
        #expect(path(.vscode, moved) == "/c/mcp-config.json")
        #expect(path(.codex, moved) == nil)
    }

    @Test("Only the backup from before the last change stays, and nothing else is deleted")
    func olderBackupsAreRemoved() throws {
        let prefix = "mcp.json.gancho-backup-"
        let notOurs = [
            "\(prefix)notes", "\(prefix)20250101-000000.bak", "\(prefix)20250101-000000-1",
            "\(prefix)20250101-000000-", "other.json.gancho-backup-20250101-000000"
        ]
        for name in notOurs { try Data().write(to: directory.appendingPathComponent(name)) }
        let folder = directory.appendingPathComponent("\(prefix)20250102-000000")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let link = directory.appendingPathComponent("\(prefix)20250103-000000")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        let kept = Set(try backups())

        try Data("{}".utf8).write(to: file)
        _ = try connect()
        _ = try connect(scope: .boards)
        let previous = try Data(contentsOf: file)
        let backup = try #require(try connect(scope: .all).backup)

        #expect(Set(try backups()) == kept.union([backup.lastPathComponent]))
        #expect(try Data(contentsOf: backup) == previous)
        let attributes = try FileManager.default.attributesOfItem(atPath: backup.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
    }

    private func makeBackup(_ text: String, age: TimeInterval) throws -> String {
        let name = "mcp.json.gancho-backup-20250101-\(Int(100_000 + age))"
        let url = directory.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: url.path)
        return name
    }

    @Test(
        "An older backup stays while it has something the file and the newest one lost",
        arguments: [
            (#"{"mcpServers":{"a":{"env":{"KEY":"1"}}}}"#, ""),
            (#"{"mcpServers":{"a":{"env":{"KEY":"1"}}}}"#, #"{"mcpServers":{}}"#),
            (#"{"mcpServers":{"a":{"env":{"KEY":"1"}}}}"#, #"{"mcpServers":{"a":{"env":{}}}}"#),
            (#"{"theme":"dark"}"#, "{}"),
            ("{ cut", "{}")
        ])
    func lostContentKeepsItsBackup(older: String, reset: String) throws {
        let name = try makeBackup(older, age: 60)
        if older != "{ cut" { _ = try makeBackup(older, age: 90) }
        try Data(reset.utf8).write(to: file)
        #expect(try connect().backup != nil)
        #expect(try backups().count == 2)
        #expect(try backups().contains(name))

        // Nothing is missing once the client has it again.
        guard older != "{ cut" else { return }
        try Data(older.utf8).write(to: file)
        _ = try connect(after: 60)
        #expect(try !backups().contains(name))
    }

    @Test("A connection that makes no backup still deletes the older ones")
    func pruningWithoutANewBackup() throws {
        let server = #"{"mcpServers":{"a":{"command":"/a"},"gancho":{"command":"/old"}}}"#
        _ = try makeBackup(server, age: 90)
        let newest = try makeBackup(server, age: 60)
        _ = try makeBackup("{}", age: 30)
        // The client's file is gone, so only the backup has the server.
        #expect(try connect().backup == nil)
        #expect(try backups() == [newest])

        _ = try makeBackup("{}", age: 90)
        #expect(try connect(after: 60).backup == nil)
        #expect(try backups() == [newest])
    }

    @Test("A change the client saved meanwhile is not overwritten")
    func concurrentChangeWins() throws {
        let original = Data("{}".utf8)
        try original.write(to: file)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: file.path)
        let entry = MCPClientEntry(command: "/gancho", grant: "ID", storeDirectory: store)
        func hidden() throws -> [URL] {
            try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil
            ).filter { $0.lastPathComponent.hasPrefix(".") }
        }
        #expect(throws: MCPClientConfigError.writeFailed) {
            try MCPClientConfigFile.write(
                entry, client: .cursor, replacing: original, to: file, now: now
            ) {
                let staged = try #require(try hidden().first)
                let attributes = try FileManager.default.attributesOfItem(atPath: staged.path)
                #expect(attributes[.posixPermissions] as? Int == 0o600)
                try Data(#"{"saved":"by the client"}"#.utf8).write(to: file)
            }
        }
        #expect(try String(contentsOf: file, encoding: .utf8) == #"{"saved":"by the client"}"#)
        #expect(try backups().isEmpty)
        #expect(try hidden().isEmpty)

        _ = try connect()
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect(attributes[.posixPermissions] as? Int == 0o644)
    }

    @Test("When the grant can't be saved, the client's file goes back to how it was")
    func saveFailureRestoresTheFile() throws {
        try Data("{}".utf8).write(to: file)
        let first = try connect()
        let before = try Data(contentsOf: file)
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: store.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: store.path) }

        #expect(throws: (any Error).self) { try connect(scope: .all, after: 60) }
        #expect(try Data(contentsOf: file) == before)
        #expect(
            try backups() == [first.backup?.lastPathComponent],
            "rollback must remove only the backup it made")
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
        _ = try MCPClientConfigFile.write(
            entry, client: .cursor, replacing: nil, to: file, now: now)

        let result = try connect(scope: .metadata, after: 60)
        #expect(result.grant.id != reviewed.id)
        let savedReviewed = try #require(result.config.grants.first { $0.id == reviewed.id })
        #expect(savedReviewed.revokedAt != nil)
        #expect(result.grant.contextPack?.clipIDs.isEmpty == true)
    }

    @Test(
        "A file that isn't the expected JSON is left alone and no access is granted",
        arguments: [
            "{ not json", "[1]", #"{"mcpServers":["x"]}"#, "// note\n{}",
            #"{"a":1,"mcpServers":{},"mcpServers":{}}"#
        ])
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

    @Test("Claude Code and Codex get one command that a shell reads back unchanged")
    func setupCommands() {
        let entry = MCPClientEntry(
            command: "/Applications/My Gancho.app/gancho-cli", grant: "ID",
            storeDirectory: SharedStorageLocation.macAppStoreDirectory)
        #expect(
            entry.setupCommand(for: .claudeCode)
                == "claude mcp remove --scope user gancho 2>/dev/null; "
                + "claude mcp add --scope user gancho -- "
                + "'/Applications/My Gancho.app/gancho-cli' mcp --grant ID")
        let moved = MCPClientEntry(
            command: "/gancho", grant: "ID", storeDirectory: URL(fileURLWithPath: "/it's here"))
        #expect(
            moved.setupCommand(for: .codex)
                == #"codex mcp add gancho --env 'GANCHO_STORE_DIR=/it'\''s here' "#
                + "-- /gancho mcp --grant ID")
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
