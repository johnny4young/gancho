import Foundation
import Testing

@testable import GanchoKit

@Suite("MCP client schemas and backup pruning")
final class MCPClientBackupAndSchemaTests {
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("gancho-schema-\(UUID().uuidString)", isDirectory: true)
    private let board = Pinboard(id: UUID(), name: "Docs", sfSymbol: "folder")
    private let now = Date(timeIntervalSince1970: 100_000)
    private var store: URL { directory.appendingPathComponent("store", isDirectory: true) }
    private var file: URL { directory.appendingPathComponent("mcp-config.json") }

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private func connect(
        client: MCPClientKind, scope: MCPAccessScope = .metadata, after: TimeInterval = 0,
        file: URL? = nil
    ) throws -> MCPClientConnection.Result {
        try MCPClientConnection(client: client, board: board, scope: scope, lifetime: 3_600)
            .connect(
                configURL: file ?? self.file, command: "/usr/local/bin/gancho",
                storeDirectory: store, now: now.addingTimeInterval(after))
    }

    private func jsonObject(at url: URL) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func backupNames(for url: URL? = nil) -> [String] {
        MCPClientConfigFile.existingBackups(for: url ?? file).map(\.url.lastPathComponent).sorted()
    }

    @Test("Gemini CLI creates a valid config from an empty file and preserves extra keys")
    func geminiCLIMergeAndPreserve() throws {
        let geminiFile = directory.appendingPathComponent("settings.json")
        try Data("  \n".utf8).write(to: geminiFile)

        let first = try connect(client: .geminiCLI, file: geminiFile)
        var root = try jsonObject(at: geminiFile)
        var servers = try #require(root["mcpServers"] as? [String: [String: Any]])
        #expect(servers["gancho"]?["command"] as? String == "/usr/local/bin/gancho")
        #expect(servers["gancho"]?["type"] == nil)
        #expect(servers["gancho"]?["tools"] == nil)
        #expect(
            servers["gancho"]?["args"] as? [String] == [
                "mcp", "--grant", first.grant.id.uuidString
            ])

        let withExtras = """
            {"theme":"dark","mcpServers":{"other":{"command":"/bin/echo","env":{"T":"$MY_VAR"}},\
            "gancho":{"disabled":false}}}
            """
        try Data(withExtras.utf8).write(to: geminiFile)
        let second = try connect(client: .geminiCLI, scope: .all, after: 60, file: geminiFile)
        root = try jsonObject(at: geminiFile)
        #expect(root["theme"] as? String == "dark")
        servers = try #require(root["mcpServers"] as? [String: [String: Any]])
        #expect((servers["other"]?["env"] as? [String: String])?["T"] == "$MY_VAR")
        #expect(servers["gancho"]?["disabled"] as? Bool == false)
        #expect(
            servers["gancho"]?["args"] as? [String] == [
                "mcp", "--grant", second.grant.id.uuidString
            ])

        let third = try connect(client: .geminiCLI, scope: .metadata, after: 120, file: geminiFile)
        let revoked = try #require(third.config.grants.first { $0.id == second.grant.id })
        #expect(revoked.revokedAt != nil)
        #expect(third.config.resolveGrant(id: second.grant.id, at: now) == .revoked(revoked))
    }

    @Test("VS Code writes stdio type and default tools only when absent")
    func vscodeSchemaAndPreserve() throws {
        try Data("".utf8).write(to: file)
        let first = try connect(client: .vscode)
        var root = try jsonObject(at: file)
        var servers = try #require(root["mcpServers"] as? [String: [String: Any]])
        #expect(servers["gancho"]?["type"] as? String == "stdio")
        #expect(servers["gancho"]?["tools"] as? [String] == ["*"])
        #expect(
            servers["gancho"]?["args"] as? [String] == [
                "mcp", "--grant", first.grant.id.uuidString
            ])

        let narrowed = """
            {"inputs":[{"id":"x"}],"mcpServers":{"other":{"command":"/bin/ls"},\
            "gancho":{"tools":["search_clips"],"extra":true}}}
            """
        try Data(narrowed.utf8).write(to: file)
        let second = try connect(client: .vscode, scope: .all, after: 60)
        root = try jsonObject(at: file)
        #expect((root["inputs"] as? [[String: String]])?.first?["id"] == "x")
        servers = try #require(root["mcpServers"] as? [String: [String: Any]])
        #expect(servers["other"]?["command"] as? String == "/bin/ls")
        #expect(servers["gancho"]?["type"] as? String == "stdio")
        #expect(servers["gancho"]?["tools"] as? [String] == ["search_clips"])
        #expect(servers["gancho"]?["extra"] as? Bool == true)

        let third = try connect(client: .vscode, scope: .metadata, after: 120)
        let revoked = try #require(third.config.grants.first { $0.id == second.grant.id })
        #expect(revoked.revokedAt != nil)
        #expect(third.config.resolveGrant(id: second.grant.id, at: now) == .revoked(revoked))
    }

    @Test(
        "Commented and malformed JSON files are rejected without changing them",
        arguments: [
            (MCPClientKind.geminiCLI, "// comment\n{\"mcpServers\":{}}"),
            (MCPClientKind.vscode, "{\n  // comment\n  \"mcpServers\": {}\n}"),
            (MCPClientKind.geminiCLI, "[1, 2]"),
            (MCPClientKind.vscode, "{\"mcpServers\": \"nope\"}")
        ])
    func rejectsCommentedAndMalformed(client: MCPClientKind, content: String) throws {
        try Data(content.utf8).write(to: file)
        #expect(throws: MCPClientConfigError.unexpectedFormat) { try connect(client: client) }
        #expect(try String(contentsOf: file, encoding: .utf8) == content)
        #expect(MCPServerConfig.load(fromStoreDirectory: store) == MCPServerConfig())
    }

    @Test("Codex produces a shell-quoted command with no remove prefix or trailing newline")
    func codexCommand() throws {
        let storeWithSpace = URL(fileURLWithPath: "/tmp/it's my store", isDirectory: true)
        let entry = MCPClientEntry(
            command: "/Applications/My Gancho.app/gancho-cli", grant: "GRANT-1",
            storeDirectory: storeWithSpace)
        let expected =
            "codex mcp add gancho --env 'GANCHO_STORE_DIR=/tmp/it'\\''s my store' "
            + "-- '/Applications/My Gancho.app/gancho-cli' mcp --grant GRANT-1"
        #expect(entry.setupCommand(for: .codex) == expected)
        #expect(entry.setupText(for: .codex) == expected)
        #expect(expected.last != "\n")
        #expect(!expected.contains("remove"))
        #expect(entry.setupCommand(for: .cursor) == nil)
        #expect(entry.setupText(for: .cursor) == entry.json(for: .cursor))
        let vscodeJSON = try #require(
            JSONSerialization.jsonObject(with: Data(entry.json(for: .vscode).utf8))
                as? [String: Any])
        let vscodeServer = try #require(
            (vscodeJSON["mcpServers"] as? [String: [String: Any]])?["gancho"])
        #expect(vscodeServer["type"] as? String == "stdio")
        #expect(vscodeServer["tools"] as? [String] == ["*"])
    }

    @Test("Connecting three times leaves exactly one backup equal to the state before the last")
    func prunesAcrossThreeConnects() throws {
        try Data("{\"v\":0}".utf8).write(to: file)
        let r1 = try connect(client: .vscode, scope: .metadata, after: 0)
        let after1 = try Data(contentsOf: file)
        let r2 = try connect(client: .vscode, scope: .boards, after: 10)
        let after2 = try Data(contentsOf: file)
        let r3 = try connect(client: .vscode, scope: .all, after: 20)

        #expect(r1.backup != nil && r2.backup != nil)
        let latest = try #require(r3.backup)
        #expect(backupNames() == [latest.lastPathComponent])
        #expect(try Data(contentsOf: latest) == after2)
        #expect(try Data(contentsOf: latest) != after1)
        let attrs = try FileManager.default.attributesOfItem(atPath: latest.path)
        #expect(attrs[.posixPermissions] as? Int == 0o600)
    }

    @Test("Three connects in the same second keep only the pre-last-write backup")
    func prunesSameSecondConnects() throws {
        try Data("{\"v\":0}".utf8).write(to: file)
        _ = try connect(client: .geminiCLI, scope: .metadata, after: 0)
        _ = try connect(client: .geminiCLI, scope: .boards, after: 0)
        let after2 = try Data(contentsOf: file)
        let r3 = try connect(client: .geminiCLI, scope: .all, after: 0)
        let latest = try #require(r3.backup)
        #expect(backupNames() == [latest.lastPathComponent])
        #expect(try Data(contentsOf: latest) == after2)
    }

    @Test("Only exact regular-file Gancho backup names are matched and pruned")
    func ignoresLookalikesSymlinksAndDirectories() throws {
        try Data("{}".utf8).write(to: file)
        let target = file.lastPathComponent
        let keep = [
            "\(target).gancho-backup-notes",
            "\(target).gancho-backup-20261231-010203.bak",
            "\(target).gancho-backup-20261231-010203-01",
            "\(target).gancho-backup-20261231-010203-1",
            "\(target).gancho-backup-20261231--010203",
            "\(target).gancho-backup-20261231-010203-",
            "\(target).gancho-backup--20261231-010203",
            "other.json.gancho-backup-20261231-010203"
        ]
        for name in keep {
            try Data("keep".utf8).write(to: directory.appendingPathComponent(name))
        }
        let matchingDir = directory.appendingPathComponent(
            "\(target).gancho-backup-20250101-000000", isDirectory: true)
        try FileManager.default.createDirectory(at: matchingDir, withIntermediateDirectories: true)
        let symlinkTarget = directory.appendingPathComponent("target.txt")
        try Data("target".utf8).write(to: symlinkTarget)
        let symlink = directory.appendingPathComponent("\(target).gancho-backup-20250102-000000")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: symlinkTarget)

        let oldRegular = directory.appendingPathComponent("\(target).gancho-backup-20250103-000000")
        try Data("old".utf8).write(to: oldRegular)
        #expect(
            MCPClientConfigFile.existingBackups(for: file).map(\.url.lastPathComponent)
                == [oldRegular.lastPathComponent])

        let result = try connect(client: .vscode)
        let latest = try #require(result.backup)
        #expect(backupNames() == [latest.lastPathComponent])
        #expect(!FileManager.default.fileExists(atPath: oldRegular.path))
        for name in keep {
            #expect(
                FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path))
        }
        #expect(FileManager.default.fileExists(atPath: matchingDir.path))
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: symlink.path)) != nil)
    }

    @Test("A backup created after the snapshot survives pruning")
    func concurrentBackupSurvivesSnapshotPrune() throws {
        let older = directory.appendingPathComponent(
            "mcp-config.json.gancho-backup-20250101-000000")
        let concurrent = directory.appendingPathComponent(
            "mcp-config.json.gancho-backup-20250101-000001")
        try Data("older".utf8).write(to: older)
        let snapshot = MCPClientConfigFile.existingBackups(for: file)
        try Data("concurrent".utf8).write(to: concurrent)

        MCPClientConfigFile.pruneBackups(snapshot)
        #expect(!FileManager.default.fileExists(atPath: older.path))
        #expect(FileManager.default.fileExists(atPath: concurrent.path))
    }

    @Test("Rollback and failed restore leave pre-existing older backups untouched")
    func rollbackPreservesOlderBackups() throws {
        try Data("{}".utf8).write(to: file)
        let first = try connect(client: .cursor)
        let older = try #require(first.backup)
        let before = try Data(contentsOf: file)
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: store.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: store.path) }

        #expect(throws: (any Error).self) { try connect(client: .cursor, scope: .all, after: 60) }
        #expect(try Data(contentsOf: file) == before)
        #expect(backupNames() == [older.lastPathComponent])

        struct RestoreFailed: Error {}
        #expect(throws: (any Error).self) {
            try MCPClientConnection(client: .cursor, board: board, scope: .all, lifetime: 3_600)
                .connect(
                    configURL: file, command: "/usr/local/bin/gancho", storeDirectory: store,
                    now: now.addingTimeInterval(120), restore: { _, _ in throw RestoreFailed() })
        }
        #expect(FileManager.default.fileExists(atPath: older.path))
        #expect(backupNames().count == 2)
    }

    @Test("Symlink config files prune older backups in the target directory")
    func symlinkTargetPruning() throws {
        let target = directory.appendingPathComponent("real-settings.json")
        let link = directory.appendingPathComponent("link-settings.json")
        try Data("{\"v\":0}".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        _ = try connect(client: .geminiCLI, scope: .metadata, after: 0, file: link)
        let after1 = try Data(contentsOf: target)
        let second = try connect(client: .geminiCLI, scope: .all, after: 10, file: link)
        let latest = try #require(second.backup)
        #expect(backupNames(for: link) == [latest.lastPathComponent])
        #expect(try Data(contentsOf: latest) == after1)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path)
    }

    @Test("pruneBackups skips paths whose inode changed or that were swapped for a directory")
    func pruneBackupsSkipsInodeMismatchAndDirectorySwap() throws {
        let manager = FileManager.default
        let replaced = directory.appendingPathComponent(
            "mcp-config.json.gancho-backup-20250101-000000")
        let swapped = directory.appendingPathComponent(
            "mcp-config.json.gancho-backup-20250101-000001")
        try Data("old-1".utf8).write(to: replaced)
        try Data("old-2".utf8).write(to: swapped)
        let snapshot = MCPClientConfigFile.existingBackups(for: file)
        #expect(snapshot.count == 2)

        let replacement = directory.appendingPathComponent("replacement.tmp")
        try Data("new-1".utf8).write(to: replacement)
        try manager.removeItem(at: replaced)
        try manager.moveItem(at: replacement, to: replaced)

        try manager.removeItem(at: swapped)
        try manager.createDirectory(at: swapped, withIntermediateDirectories: true)

        MCPClientConfigFile.pruneBackups(snapshot)
        #expect(try Data(contentsOf: replaced) == Data("new-1".utf8))
        var isDir: ObjCBool = false
        #expect(manager.fileExists(atPath: swapped.path, isDirectory: &isDir))
        #expect(isDir.boolValue)
    }

    @Test("VS Code treats null tools as absent and rejects malformed tools values")
    func vscodeToolsValidation() throws {
        try Data("{\"mcpServers\":{\"gancho\":{\"tools\":null}}}".utf8).write(to: file)
        _ = try connect(client: .vscode)
        let root = try jsonObject(at: file)
        let servers = try #require(root["mcpServers"] as? [String: [String: Any]])
        #expect(servers["gancho"]?["tools"] as? [String] == ["*"])

        let malformed = [
            "{\"mcpServers\":{\"gancho\":{\"tools\":\"all\"}}}",
            "{\"mcpServers\":{\"gancho\":{\"tools\":[123]}}}",
            "{\"mcpServers\":{\"gancho\":{\"tools\":[true]}}}",
            "{\"mcpServers\":{\"gancho\":{\"tools\":[\"search_clips\",1]}}}",
            "{\"mcpServers\":{\"gancho\":{\"tools\":{}}}}"
        ]
        for payload in malformed {
            try Data(payload.utf8).write(to: file)
            #expect(throws: MCPClientConfigError.unexpectedFormat) {
                try connect(client: .vscode, after: 10)
            }
            #expect(try String(contentsOf: file, encoding: .utf8) == payload)
        }
    }

    @Test("shellQuoted quotes empty words and words with a leading equals sign")
    func shellQuotedEdgeCases() {
        #expect(MCPClientEntry.shellQuoted("") == "''")
        #expect(MCPClientEntry.shellQuoted("=ls") == "'=ls'")
        #expect(MCPClientEntry.shellQuoted("A=B") == "A=B")
    }
}
