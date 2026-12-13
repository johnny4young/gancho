import Foundation
import GanchoKit
import Testing

@testable import gancho

@Suite("gancho connect — one-step MCP configuration")
struct CLIConnectTests {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-cli-connect-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("CLIOptions treats --print as a switch without swallowing following positionals")
    func printSwitchDoesNotSwallowPositional() {
        let options = CLIOptions(["--client", "cursor", "--print", "extra"])
        #expect(options.value("client") == "cursor")
        #expect(options.flag("print"))
        #expect(options.positionals == ["extra"])
    }

    @Test("connect creates one minimal grant, preserves siblings, backs up, and stays idempotent")
    func connectCreatesMinimalGrantAndIsIdempotent() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let storeDir = dir.appendingPathComponent("store", isDirectory: true)
        let configURL = dir.appendingPathComponent("claude_desktop_config.json")
        let preExisting = """
            {"mcpServers":{"existing":{"command":"/usr/bin/true","args":[]}}}
            """
        try Data(preExisting.utf8).write(to: configURL)

        let board = Pinboard(id: UUID(), name: "Docs", sfSymbol: "folder")
        let now = Date(timeIntervalSince1970: 100_000)

        let first = try CLIConnect.execute(
            args: [
                "--client", "claude-desktop",
                "--board", board.id.uuidString,
                "--config", configURL.path
            ],
            boards: [board],
            storeDirectory: storeDir,
            executablePath: "/opt/homebrew/bin/gancho",
            now: now)

        #expect(first.grant.scope == .metadata)
        #expect(first.grant.accessMode == .readOnly)
        #expect(first.grant.contextPack?.boardID == board.id)
        #expect(first.grant.contextPack?.timeScope == .lastWeek)
        #expect(first.backupURL != nil)

        let configAfterFirst = MCPServerConfig.load(fromStoreDirectory: storeDir)
        #expect(configAfterFirst.isEnabled)
        #expect(configAfterFirst.grants.count == 1)

        // Repeating the exact connect command renews the grant instead of duplicating it.
        let second = try CLIConnect.execute(
            args: [
                "--client", "claude-desktop",
                "--board", board.id.uuidString,
                "--config", configURL.path
            ],
            boards: [board],
            storeDirectory: storeDir,
            executablePath: "/opt/homebrew/bin/gancho",
            now: now.addingTimeInterval(3_600))

        #expect(second.grant.id == first.grant.id)
        let configAfterSecond = MCPServerConfig.load(fromStoreDirectory: storeDir)
        #expect(configAfterSecond.grants.count == 1)

        let root = try #require(
            JSONSerialization.jsonObject(with: try Data(contentsOf: configURL)) as? [String: Any])
        let servers = try #require(root["mcpServers"] as? [String: Any])
        #expect(servers.keys.sorted() == ["existing", "gancho"])
        let gancho = try #require(servers["gancho"] as? [String: Any])
        #expect(gancho["command"] as? String == "/opt/homebrew/bin/gancho")
        #expect(gancho["args"] as? [String] == ["mcp", "--grant", first.grant.id.uuidString])
    }

    @Test("connect --print emits valid JSON without touching the client config file")
    func connectPrintLeavesConfigUntouched() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let storeDir = dir.appendingPathComponent("store", isDirectory: true)
        let configURL = dir.appendingPathComponent("cursor-mcp.json")
        let board = Pinboard(id: UUID(), name: "Work", sfSymbol: "briefcase")

        let outcome = try CLIConnect.execute(
            args: [
                "--client", "cursor",
                "--board", board.id.uuidString,
                "--print",
                "--config", configURL.path
            ],
            boards: [board],
            storeDirectory: storeDir,
            executablePath: "/Applications/Gancho.app/Contents/MacOS/gancho-cli")

        let printed = try #require(outcome.printedJSON)
        #expect(printed.contains("\"gancho\""))
        #expect(printed.contains(outcome.grant.id.uuidString))
        #expect(!FileManager.default.fileExists(atPath: configURL.path))
    }

    @Test("connect aborts on malformed client JSON without creating an orphan grant")
    func connectMalformedConfigCreatesNoOrphanGrant() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let storeDir = dir.appendingPathComponent("store", isDirectory: true)
        let configURL = dir.appendingPathComponent("bad.json")
        try Data("{not json".utf8).write(to: configURL)
        let board = Pinboard(id: UUID(), name: "Work", sfSymbol: "briefcase")

        #expect(throws: MCPClientConfigError.self) {
            _ = try CLIConnect.execute(
                args: [
                    "--client", "claude-desktop",
                    "--board", board.id.uuidString,
                    "--config", configURL.path
                ],
                boards: [board],
                storeDirectory: storeDir,
                executablePath: "/opt/homebrew/bin/gancho")
        }
        #expect(MCPServerConfig.load(fromStoreDirectory: storeDir).grants.isEmpty)
    }

    @Test("connect --print leaves a disabled MCP server disabled and rejects excessive expiry")
    func connectPrintDoesNotEnableAndValidatesExpiry() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let storeDir = dir.appendingPathComponent("store", isDirectory: true)
        try MCPServerConfig(isEnabled: false, grants: []).save(toStoreDirectory: storeDir)
        let board = Pinboard(id: UUID(), name: "Work", sfSymbol: "briefcase")

        _ = try CLIConnect.execute(
            args: [
                "--client", "cursor",
                "--board", board.id.uuidString,
                "--print"
            ],
            boards: [board],
            storeDirectory: storeDir,
            executablePath: "/opt/homebrew/bin/gancho")
        #expect(!MCPServerConfig.load(fromStoreDirectory: storeDir).isEnabled)

        #expect(throws: CLIConnect.Failure.invalidExpiryHours("99999")) {
            _ = try CLIConnect.parseRequest([
                "--client", "cursor",
                "--board", board.id.uuidString,
                "--expires-hours", "99999"
            ])
        }
    }

    @Test("connect rolls back a newly created grant if writing the config file fails")
    func connectRollsBackGrantOnWriteFailure() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let storeDir = dir.appendingPathComponent("store", isDirectory: true)
        // Point --config at a directory so reading/writing fails after validation.
        let blockingDir = dir.appendingPathComponent("not-a-file", isDirectory: true)
        try FileManager.default.createDirectory(at: blockingDir, withIntermediateDirectories: true)
        let board = Pinboard(id: UUID(), name: "Work", sfSymbol: "briefcase")

        #expect(throws: (any Error).self) {
            _ = try CLIConnect.execute(
                args: [
                    "--client", "cursor",
                    "--board", board.id.uuidString,
                    "--config", blockingDir.path
                ],
                boards: [board],
                storeDirectory: storeDir,
                executablePath: "/opt/homebrew/bin/gancho")
        }
        let reloaded = MCPServerConfig.load(fromStoreDirectory: storeDir)
        #expect(reloaded.grants.isEmpty)
        #expect(!reloaded.isEnabled)
    }
}
