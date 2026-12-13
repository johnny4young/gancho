import Foundation
import Testing

@testable import GanchoKit

@Suite("MCP client config writer, grant renewal, and server.json")
struct MCPClientConfigTests {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-mcp-cfg-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("Write merges into existing JSON, preserves sibling servers, and writes a .bak backup")
    func writeMergesPreservesSiblingsAndBacksUp() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let configURL = dir.appendingPathComponent("claude_desktop_config.json")
        let original = """
            {
              "theme": "dark",
              "mcpServers": {
                "other": {
                  "command": "/usr/local/bin/other",
                  "args": ["--serve"]
                }
              }
            }
            """
        try Data(original.utf8).write(to: configURL)

        let grantID = UUID()
        let entry = MCPClientEntry(command: "/opt/homebrew/bin/gancho", grantID: grantID)
        let backupURL = try MCPClientConfigWriter.write(entry: entry, to: configURL)

        let backup = try #require(backupURL)
        #expect(try String(contentsOf: backup, encoding: .utf8) == original)

        let updatedData = try Data(contentsOf: configURL)
        let root = try #require(
            JSONSerialization.jsonObject(with: updatedData) as? [String: Any])
        #expect(root["theme"] as? String == "dark")
        let servers = try #require(root["mcpServers"] as? [String: Any])
        #expect(servers.keys.sorted() == ["gancho", "other"])
        let gancho = try #require(servers["gancho"] as? [String: Any])
        #expect(gancho["command"] as? String == "/opt/homebrew/bin/gancho")
        #expect(gancho["args"] as? [String] == ["mcp", "--grant", grantID.uuidString])
    }

    @Test("Writing twice is idempotent and does not duplicate the gancho server entry")
    func writingTwiceIsIdempotent() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let configURL = dir.appendingPathComponent("mcp.json")
        let firstID = UUID()
        let secondID = UUID()

        try MCPClientConfigWriter.write(
            entry: MCPClientEntry(command: "/usr/local/bin/gancho", grantID: firstID),
            to: configURL)
        try MCPClientConfigWriter.write(
            entry: MCPClientEntry(command: "/usr/local/bin/gancho", grantID: secondID),
            to: configURL)

        let root = try #require(
            JSONSerialization.jsonObject(with: try Data(contentsOf: configURL)) as? [String: Any])
        let servers = try #require(root["mcpServers"] as? [String: Any])
        #expect(Array(servers.keys) == ["gancho"])
        let gancho = try #require(servers["gancho"] as? [String: Any])
        #expect(gancho["args"] as? [String] == ["mcp", "--grant", secondID.uuidString])
    }

    @Test("Malformed or non-object JSON aborts without modifying the file or writing a backup")
    func malformedConfigAbortsUntouched() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let cases = [
            "{ not valid json",
            "[\"array-root\"]",
            "{\"mcpServers\": [\"not-an-object\"]}"
        ]
        for (index, raw) in cases.enumerated() {
            let configURL = dir.appendingPathComponent("bad-\(index).json")
            try Data(raw.utf8).write(to: configURL)

            #expect(throws: MCPClientConfigError.self) {
                try MCPClientConfigWriter.write(
                    entry: MCPClientEntry(command: "/opt/homebrew/bin/gancho", grantID: UUID()),
                    to: configURL)
            }
            #expect(try String(contentsOf: configURL, encoding: .utf8) == raw)
            #expect(
                !FileManager.default.fileExists(
                    atPath: configURL.appendingPathExtension("bak").path))
        }
    }

    @Test("Renewing an expired grant preserves its ID while refusing revoked grants")
    func renewGrantPreservesIDAndRefusesRevoked() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let expired = MCPClientGrant(
            clientName: "Cursor",
            scope: .metadata,
            accessMode: .readOnly,
            contextPack: MCPContextPack(name: "Work", boardID: UUID(), timeScope: .lastWeek),
            createdAt: now.addingTimeInterval(-3_600),
            expiresAt: now.addingTimeInterval(-60))
        let revoked = MCPClientGrant(
            clientName: "Revoked",
            scope: .metadata,
            accessMode: .readOnly,
            contextPack: MCPContextPack(name: "Work", boardID: UUID(), timeScope: .lastWeek),
            createdAt: now.addingTimeInterval(-3_600),
            expiresAt: now.addingTimeInterval(-60),
            revokedAt: now.addingTimeInterval(-120))
        var config = MCPServerConfig(isEnabled: true, grants: [expired, revoked])

        let nextExpiry = now.addingTimeInterval(7 * 24 * 60 * 60)
        let renewedResult = config.renewGrant(id: expired.id, expiresAt: nextExpiry, now: now)
        let renewed = try #require(renewedResult)
        #expect(renewed.id == expired.id)
        #expect(renewed.expiresAt == nextExpiry)
        #expect(config.resolveGrant(id: expired.id, at: now) == .active(renewed))

        #expect(config.renewGrant(id: revoked.id, expiresAt: nextExpiry, now: now) == nil)
        #expect(config.renewGrant(id: expired.id, expiresAt: now, now: now) == nil)
    }

    @Test("Root server.json conforms to MCP registry fields and matches Homebrew cask version")
    func rootServerJSONMatchesCask() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let serverData = try Data(contentsOf: repoRoot.appendingPathComponent("server.json"))
        let server = try #require(
            JSONSerialization.jsonObject(with: serverData) as? [String: Any])
        #expect(
            server["$schema"] as? String
                == "https://static.modelcontextprotocol.io/schemas/2025-12-11/server.schema.json")
        let description = try #require(server["description"] as? String)
        #expect(description.count <= 100)
        let version = try #require(server["version"] as? String)

        let caskText = try String(
            contentsOf: repoRoot.appendingPathComponent("packaging/Casks/gancho.rb"),
            encoding: .utf8)
        #expect(caskText.contains("version \"\(version)\""))

        let packages = try #require(server["packages"] as? [[String: Any]])
        let first = try #require(packages.first)
        #expect(first["registryType"] as? String == "homebrew")
        #expect(first["version"] as? String == version)
    }

    @Test("Merge accepts whitespace-only existing JSON and preserves custom entry fields")
    func mergeWhitespaceAndPreservesEntryFields() throws {
        let entry = MCPClientEntry(command: "/opt/homebrew/bin/gancho", grantID: UUID())
        let fromWhitespace = try MCPClientConfigWriter.merge(
            existingData: Data("   \n\t\n".utf8), entry: entry)
        let emptyRoot = try #require(
            JSONSerialization.jsonObject(with: fromWhitespace) as? [String: Any])
        #expect((emptyRoot["mcpServers"] as? [String: Any])?["gancho"] != nil)

        let existing = Data(
            """
            {"mcpServers":{"gancho":{"command":"/old","args":[],"env":{"FOO":"1"},"disabled":false}}}
            """.utf8)
        let merged = try MCPClientConfigWriter.merge(existingData: existing, entry: entry)
        let root = try #require(JSONSerialization.jsonObject(with: merged) as? [String: Any])
        let servers = try #require(root["mcpServers"] as? [String: Any])
        let gancho = try #require(servers["gancho"] as? [String: Any])
        #expect((gancho["env"] as? [String: String])?["FOO"] == "1")
        #expect(gancho["disabled"] as? Bool == false)
    }

    @Test("Write follows symlinks, preserves the link, and clamps file mode to non-executable")
    func writeFollowsSymlinksAndClampsPermissions() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let target = dir.appendingPathComponent("real-mcp.json")
        let link = dir.appendingPathComponent("link-mcp.json")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let entry = MCPClientEntry(command: "/opt/homebrew/bin/gancho", grantID: UUID())
        _ = try MCPClientConfigWriter.write(entry: entry, to: link)

        let linkAttrs = try FileManager.default.attributesOfItem(atPath: link.path)
        #expect(linkAttrs[.type] as? FileAttributeType == .typeSymbolicLink)
        let targetAttrs = try FileManager.default.attributesOfItem(atPath: target.path)
        let mode = try #require(targetAttrs[.posixPermissions] as? Int)
        #expect(mode == 0o600)
    }

    @Test("resolvedExecutablePath ignores non-executable paths")
    func resolvedExecutablePathRejectsNonExecutable() {
        let missing = URL(fileURLWithPath: "/nonexistent/relative/gancho")
        let resolved = MCPClientEntry.resolvedExecutablePath(executableURL: missing)
        #expect(resolved != missing.path)
    }
}
