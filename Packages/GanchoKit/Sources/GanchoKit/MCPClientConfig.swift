import Foundation

/// Supported local MCP clients with known JSON configuration paths and entry
/// formats. Keeping the table explicit avoids guessing third-party locations.
public enum MCPClientKind: String, Sendable, CaseIterable, Identifiable, Codable {
    case claudeDesktop = "claude-desktop"
    case claudeCode = "claude-code"
    case cursor
    case windsurf

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .claudeDesktop: "Claude Desktop"
        case .claudeCode: "Claude Code"
        case .cursor: "Cursor"
        case .windsurf: "Windsurf"
        }
    }

    /// Top-level JSON object key under which the client stores stdio servers.
    public var serversKey: String { "mcpServers" }

    /// Default per-user configuration file path on macOS.
    public func defaultConfigURL(
        homeDirectory: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    ) -> URL {
        switch self {
        case .claudeDesktop:
            homeDirectory
                .appendingPathComponent("Library/Application Support/Claude", isDirectory: true)
                .appendingPathComponent("claude_desktop_config.json")
        case .claudeCode:
            homeDirectory.appendingPathComponent(".claude.json")
        case .cursor:
            homeDirectory
                .appendingPathComponent(".cursor", isDirectory: true)
                .appendingPathComponent("mcp.json")
        case .windsurf:
            homeDirectory
                .appendingPathComponent(".codeium/windsurf", isDirectory: true)
                .appendingPathComponent("mcp_config.json")
        }
    }

    public static func matching(clientName: String) -> MCPClientKind? {
        let normalized = clientName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allCases.first { kind in
            kind.rawValue == normalized || kind.displayName.lowercased() == normalized
        }
    }
}

/// One stdio MCP server entry written under a client's `mcpServers` map.
public struct MCPClientEntry: Sendable, Equatable, Codable {
    public static let defaultServerName = "gancho"

    public let serverName: String
    public let command: String
    public let args: [String]

    public init(
        serverName: String = defaultServerName,
        command: String,
        grantID: UUID
    ) {
        self.serverName = serverName
        self.command = command
        self.args = ["mcp", "--grant", grantID.uuidString]
    }

    /// Preview-only initializer using an explicit placeholder instead of a
    /// fabricated grant UUID.
    public init(
        serverName: String = defaultServerName,
        command: String,
        grantIDPlaceholder: String
    ) {
        self.serverName = serverName
        self.command = command
        self.args = ["mcp", "--grant", grantIDPlaceholder]
    }

    /// Pretty-printed JSON snippet showing the exact entry to be merged.
    public func previewJSON(containerKey: String = "mcpServers") -> String {
        let payload: [String: Any] = [
            containerKey: [
                serverName: [
                    "command": command,
                    "args": args
                ]
            ]
        ]
        guard
            let data = try? JSONSerialization.data(
                withJSONObject: payload,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
            let text = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return text
    }

    /// Resolves an absolute binary path for the running CLI or bundled macOS app.
    public static func resolvedExecutablePath(
        executableURL: URL? = nil,
        bundleURL: URL? = nil
    ) -> String {
        if let executableURL {
            let resolved = executableURL.resolvingSymlinksInPath()
            if FileManager.default.isExecutableFile(atPath: resolved.path) {
                return resolved.path
            }
        }
        if let bundleURL {
            let bundled =
                bundleURL
                .appendingPathComponent("Contents/MacOS/gancho-cli")
                .resolvingSymlinksInPath()
            if FileManager.default.isExecutableFile(atPath: bundled.path) {
                return bundled.path
            }
        }
        let standardPaths = [
            "/Applications/Gancho.app/Contents/MacOS/gancho-cli",
            "/opt/homebrew/bin/gancho",
            "/usr/local/bin/gancho"
        ]
        for candidate in standardPaths where FileManager.default.isExecutableFile(atPath: candidate)
        {
            return URL(fileURLWithPath: candidate).resolvingSymlinksInPath().path
        }
        return "/Applications/Gancho.app/Contents/MacOS/gancho-cli"
    }
}

public enum MCPClientConfigError: Error, Sendable, Equatable, LocalizedError {
    case unexpectedJSONFormat(String)
    case writeFailed

    public var errorDescription: String? {
        switch self {
        case .unexpectedJSONFormat(let reason):
            "Client config has an unexpected format: \(reason)"
        case .writeFailed:
            "Could not write the client configuration file."
        }
    }
}

/// Safely merges Gancho's MCP server entry into a client's JSON configuration
/// file, backing up any existing file and refusing malformed or unexpected
/// structures without altering the file on disk.
public enum MCPClientConfigWriter: Sendable {
    /// Merges `entry` into `existingData` (or creates a new JSON object when nil
    /// or whitespace-only), preserving every unrelated top-level key and sibling
    /// server entry.
    public static func merge(
        existingData: Data?,
        entry: MCPClientEntry,
        containerKey: String = "mcpServers"
    ) throws -> Data {
        var root: [String: Any]
        if let existingData, !existingData.isEmpty {
            guard let rawText = String(data: existingData, encoding: .utf8) else {
                throw MCPClientConfigError.unexpectedJSONFormat("File is not valid UTF-8 JSON.")
            }
            if rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                root = [:]
            } else {
                let parsed: Any
                do {
                    parsed = try JSONSerialization.jsonObject(with: existingData, options: [])
                } catch {
                    throw MCPClientConfigError.unexpectedJSONFormat("File is not valid JSON.")
                }
                guard let object = parsed as? [String: Any] else {
                    throw MCPClientConfigError.unexpectedJSONFormat(
                        "Root JSON value must be an object.")
                }
                root = object
            }
        } else {
            root = [:]
        }

        var servers: [String: Any]
        if let existingServers = root[containerKey] {
            guard let object = existingServers as? [String: Any] else {
                throw MCPClientConfigError.unexpectedJSONFormat(
                    "'\(containerKey)' must be a JSON object.")
            }
            servers = object
        } else {
            servers = [:]
        }

        // Preserve any user-customized keys (e.g. `env`, `disabled`) on an existing entry.
        var entryObject = (servers[entry.serverName] as? [String: Any]) ?? [:]
        entryObject["command"] = entry.command
        entryObject["args"] = entry.args
        servers[entry.serverName] = entryObject
        root[containerKey] = servers

        let encoded = try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try verifyEncoded(encoded, entry: entry, containerKey: containerKey)
        var output = encoded
        if output.last != 0x0A { output.append(0x0A) }
        return output
    }

    /// Writes `entry` into `configURL` atomically. Resolves symlinks so
    /// dotfiles links stay intact, strips execute/special mode bits, and backs
    /// up any existing file to `.bak` first.
    @discardableResult
    public static func write(
        entry: MCPClientEntry,
        to configURL: URL,
        containerKey: String = "mcpServers"
    ) throws -> URL? {
        let fm = FileManager.default
        let existed = fm.fileExists(atPath: configURL.path)
        let targetURL = existed ? configURL.resolvingSymlinksInPath() : configURL
        let existingData = existed ? try Data(contentsOf: targetURL) : nil
        let merged = try merge(
            existingData: existingData, entry: entry, containerKey: containerKey)

        let directory = targetURL.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        var backupURL: URL?
        if let existingData {
            let backup = targetURL.appendingPathExtension("bak")
            let stagedBackup = directory.appendingPathComponent(
                ".\(backup.lastPathComponent).\(UUID().uuidString)")
            guard
                fm.createFile(
                    atPath: stagedBackup.path, contents: existingData,
                    attributes: [.posixPermissions: 0o600])
            else {
                throw MCPClientConfigError.writeFailed
            }
            do {
                try AtomicFileReplace.publish(staged: stagedBackup, as: backup)
            } catch {
                try? fm.removeItem(at: stagedBackup)
                throw error
            }
            backupURL = backup
        }

        let rawMode = try? fm.attributesOfItem(atPath: targetURL.path)[.posixPermissions] as? Int
        let permissions = rawMode.map { $0 & 0o666 } ?? 0o600
        let staged = directory.appendingPathComponent(
            ".\(targetURL.lastPathComponent).\(UUID().uuidString)")
        guard
            fm.createFile(
                atPath: staged.path, contents: merged,
                attributes: [.posixPermissions: permissions])
        else {
            throw MCPClientConfigError.writeFailed
        }
        do {
            try AtomicFileReplace.publish(staged: staged, as: targetURL)
        } catch {
            try? fm.removeItem(at: staged)
            throw error
        }
        return backupURL
    }

    private static func verifyEncoded(
        _ data: Data, entry: MCPClientEntry, containerKey: String
    ) throws {
        guard
            let root = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
            let servers = root[containerKey] as? [String: Any],
            let written = servers[entry.serverName] as? [String: Any],
            written["command"] as? String == entry.command,
            written["args"] as? [String] == entry.args
        else {
            throw MCPClientConfigError.writeFailed
        }
    }
}

extension MCPServerConfig {
    /// Default renewal window shared across the app and UI copy (7 days).
    public static let defaultRenewalInterval: TimeInterval = 7 * 24 * 60 * 60

    /// Extends an existing non-revoked grant in place, preserving its `id` so
    /// the client's MCP configuration does not need to change.
    @discardableResult
    public mutating func renewGrant(
        id: UUID,
        expiresAt: Date,
        now: Date = .now
    ) -> MCPClientGrant? {
        guard expiresAt > now,
            let index = grants.firstIndex(where: { $0.id == id }),
            grants[index].revokedAt == nil,
            grants[index].contextPack?.isExplicit == true
        else {
            return nil
        }
        grants[index].expiresAt = expiresAt
        return grants[index]
    }
}
