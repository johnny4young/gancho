import Foundation

/// The MCP clients Gancho can set up by itself.
public enum MCPClientKind: String, Sendable, CaseIterable, Identifiable {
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

    /// The client's JSON configuration file. Nil for Claude Code: it rewrites
    /// its own file while it runs, so it is set up with a command instead.
    public func configURL(
        homeDirectory: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    ) -> URL? {
        let path: String? =
            switch self {
            case .claudeDesktop: "Library/Application Support/Claude/claude_desktop_config.json"
            case .claudeCode: nil
            case .cursor: ".cursor/mcp.json"
            case .windsurf: ".codeium/windsurf/mcp_config.json"
            }
        return path.map { homeDirectory.appendingPathComponent($0) }
    }
}

/// How a client starts Gancho's server for one grant.
public struct MCPClientEntry: Sendable, Equatable {
    public static let serverName = "gancho"
    static let storeDirectoryKey = "GANCHO_STORE_DIR"

    public let command: String
    public let grant: String
    /// Set only when the grant lives outside the default store.
    public let storeDirectory: String?

    /// `grant` is text so a preview can show a placeholder before one exists.
    public init(command: String, grant: String, storeDirectory: URL) {
        self.command = command
        self.grant = grant
        let isDefault =
            storeDirectory.standardizedFileURL.path
            == SharedStorageLocation.macAppStoreDirectory.standardizedFileURL.path
        self.storeDirectory = isDefault ? nil : storeDirectory.path
    }

    var args: [String] { ["mcp", "--grant", grant] }

    /// The JSON to paste into a client's configuration file.
    public var json: String {
        let merged = try? MCPClientConfigFile.merge(self, into: nil)
        return merged.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    /// The Terminal command that adds the server to Claude Code. It removes the
    /// previous entry first, because `add` refuses a name that exists.
    public var claudeCodeCommand: String {
        var words = ["claude", "mcp", "add", "--scope", "user", Self.serverName]
        if let storeDirectory {
            words += ["--env", "\(Self.storeDirectoryKey)=\(storeDirectory)"]
        }
        let add = (words + ["--", command] + args).map(Self.shellQuoted).joined(separator: " ")
        return "claude mcp remove --scope user \(Self.serverName) 2>/dev/null; \(add)"
    }

    private static func shellQuoted(_ word: String) -> String {
        let isPlain = word.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || "-_./=".contains($0))
        }
        return isPlain ? word : "'\(word.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}

public enum MCPClientConfigError: Error, Equatable {
    /// The client's file is not the JSON Gancho expects, so it was left alone.
    case unexpectedFormat
    case writeFailed
}

/// Adds Gancho's entry to a client's JSON configuration file and keeps
/// everything else in it.
enum MCPClientConfigFile {
    private static let serversKey = "mcpServers"

    static func merge(_ entry: MCPClientEntry, into existing: Data?) throws -> Data {
        var root = try object(in: existing)
        var servers = try servers(in: root)
        // Keep what the person added to the entry, such as `disabled`.
        var server = servers[MCPClientEntry.serverName] as? [String: Any] ?? [:]
        server["command"] = entry.command
        server["args"] = entry.args
        var environment = server["env"] as? [String: Any] ?? [:]
        environment[MCPClientEntry.storeDirectoryKey] = entry.storeDirectory
        server["env"] = environment.isEmpty ? nil : environment
        servers[MCPClientEntry.serverName] = server
        root[serversKey] = servers
        return try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) + Data("\n".utf8)
    }

    /// The grant the file's current Gancho entry uses.
    static func grantID(in existing: Data?) throws -> UUID? {
        let server = try servers(in: object(in: existing))[MCPClientEntry.serverName]
        let args = (server as? [String: Any])?["args"] as? [String] ?? []
        guard let flag = args.firstIndex(of: "--grant"), args.indices.contains(flag + 1)
        else { return nil }
        return UUID(uuidString: args[flag + 1])
    }

    /// Nil when there is no file yet.
    static func read(_ url: URL) throws -> Data? {
        if FileManager.default.fileExists(atPath: url.path) {
            return try Data(contentsOf: url)
        }
        // A link to a missing file would be replaced by a plain file.
        guard (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil
        else { throw MCPClientConfigError.unexpectedFormat }
        return nil
    }

    /// Returns the backup of the previous file, or nil when there was none or
    /// nothing changed.
    static func write(_ entry: MCPClientEntry, to url: URL, now: Date) throws -> URL? {
        let existing = try read(url)
        let merged = try merge(entry, into: existing)
        guard merged != existing else { return nil }

        let target = url.resolvingSymlinksInPath()
        let directory = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var backup: URL?
        if let existing {
            let stamp = now.formatted(
                Date.VerbatimFormatStyle(
                    format: """
                        \(year: .defaultDigits)\(month: .twoDigits)\(day: .twoDigits)-\
                        \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\
                        \(minute: .twoDigits)\(second: .twoDigits)
                        """,
                    timeZone: .current, calendar: Calendar(identifier: .gregorian)))
            let name = "\(target.lastPathComponent).gancho-backup-\(stamp)"
            var url = directory.appendingPathComponent(name)
            var copy = 2
            while FileManager.default.fileExists(atPath: url.path) {
                url = directory.appendingPathComponent("\(name)-\(copy)")
                copy += 1
            }
            try publish(existing, as: url, permissions: 0o600)
            backup = url
        }
        try publish(merged, as: target, permissions: permissions(of: target))
        return backup
    }

    /// Puts back what ``read(_:)`` returned before a write.
    static func restore(_ original: Data?, to url: URL) throws {
        let target = url.resolvingSymlinksInPath()
        guard let original else { return try FileManager.default.removeItem(at: target) }
        try publish(original, as: target, permissions: permissions(of: target))
    }

    private static func permissions(of url: URL) -> Int {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attributes?[.posixPermissions] as? Int ?? 0o600
    }

    private static func publish(_ data: Data, as url: URL, permissions: Int) throws {
        let staged = url.deletingLastPathComponent().appendingPathComponent(
            ".\(url.lastPathComponent).\(UUID().uuidString)")
        guard
            FileManager.default.createFile(
                atPath: staged.path, contents: data, attributes: [.posixPermissions: permissions])
        else { throw MCPClientConfigError.writeFailed }
        try AtomicFileReplace.publish(staged: staged, as: url)
    }

    private static func object(in data: Data?) throws -> [String: Any] {
        guard let data else { return [:] }
        if String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
        {
            return [:]
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw MCPClientConfigError.unexpectedFormat }
        return root
    }

    private static func servers(in root: [String: Any]) throws -> [String: Any] {
        guard let value = root[serversKey] else { return [:] }
        guard let servers = value as? [String: Any]
        else { throw MCPClientConfigError.unexpectedFormat }
        return servers
    }
}
