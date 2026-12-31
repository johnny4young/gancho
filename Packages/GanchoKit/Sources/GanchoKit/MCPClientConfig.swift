import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// The MCP clients Gancho can set up by itself.
public enum MCPClientKind: String, Sendable, CaseIterable, Identifiable {
    case claudeDesktop = "claude-desktop"
    case claudeCode = "claude-code"
    case codex
    case cursor
    case geminiCLI = "gemini-cli"
    case vscode
    case windsurf

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .claudeDesktop: "Claude Desktop"
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .cursor: "Cursor"
        case .geminiCLI: "Gemini CLI"
        case .vscode: "VS Code"
        case .windsurf: "Windsurf"
        }
    }

    var includesTransportType: Bool { self == .vscode }
    var defaultTools: [String]? { self == .vscode ? ["*"] : nil }

    /// The client's JSON configuration file. Nil for clients set up with a
    /// command instead (Claude Code rewrites its file while running; Codex uses TOML).
    public func configURL(
        homeDirectory: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    ) -> URL? {
        let path: String? =
            switch self {
            case .claudeDesktop: "Library/Application Support/Claude/claude_desktop_config.json"
            case .claudeCode, .codex: nil
            case .cursor: ".cursor/mcp.json"
            case .geminiCLI: ".gemini/settings.json"
            case .vscode: ".copilot/mcp-config.json"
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

    /// The JSON to paste into the client's configuration file.
    public func json(for client: MCPClientKind) -> String {
        let merged = try? MCPClientConfigFile.merge(self, client: client, into: nil)
        return merged.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    /// The Terminal command for command-configured clients, without a trailing newline.
    public func setupCommand(for client: MCPClientKind) -> String? {
        switch client {
        case .claudeCode:
            var words = ["claude", "mcp", "add", "--scope", "user", Self.serverName]
            if let storeDirectory {
                words += ["--env", "\(Self.storeDirectoryKey)=\(storeDirectory)"]
            }
            let add = (words + ["--", command] + args).map(Self.shellQuoted).joined(separator: " ")
            return "claude mcp remove --scope user \(Self.serverName) 2>/dev/null; \(add)"
        case .codex:
            var words = ["codex", "mcp", "add", Self.serverName]
            if let storeDirectory {
                words += ["--env", "\(Self.storeDirectoryKey)=\(storeDirectory)"]
            }
            return (words + ["--", command] + args).map(Self.shellQuoted).joined(separator: " ")
        case .claudeDesktop, .cursor, .geminiCLI, .vscode, .windsurf:
            return nil
        }
    }

    /// The text shown by `--print` and the macOS setup preview.
    public func setupText(for client: MCPClientKind) -> String {
        setupCommand(for: client) ?? json(for: client)
    }

    static func shellQuoted(_ word: String) -> String {
        let isPlain =
            !word.isEmpty && !word.hasPrefix("=")
            && word.allSatisfy {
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

    static func merge(
        _ entry: MCPClientEntry, client: MCPClientKind, into existing: Data?
    ) throws -> Data {
        var root = try object(in: existing)
        var servers = try servers(in: root)
        // Keep what the person added to the entry, such as `disabled` or `tools`.
        var server = servers[MCPClientEntry.serverName] as? [String: Any] ?? [:]
        server["command"] = entry.command
        server["args"] = entry.args
        if client.includesTransportType {
            server["type"] = "stdio"
        }
        if let defaultTools = client.defaultTools {
            if let existingTools = server["tools"], !(existingTools is NSNull) {
                guard let array = existingTools as? [Any] else {
                    throw MCPClientConfigError.unexpectedFormat
                }
                let validated = try array.map { item -> String in
                    guard !(item is NSNumber), let tool = item as? String else {
                        throw MCPClientConfigError.unexpectedFormat
                    }
                    return tool
                }
                server["tools"] = validated
            } else {
                server["tools"] = defaultTools
            }
        }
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
    static func write(
        _ entry: MCPClientEntry, client: MCPClientKind, to url: URL, now: Date
    ) throws -> URL? {
        let existing = try read(url)
        let merged = try merge(entry, client: client, into: existing)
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
                    locale: Locale(identifier: "en_US_POSIX"),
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

    struct BackupSnapshot: Equatable, Sendable {
        let url: URL
        let device: UInt64
        let inode: UInt64
    }

    /// Regular files in the target directory that match Gancho's exact backup pattern.
    static func existingBackups(for url: URL) -> [BackupSnapshot] {
        let target = url.resolvingSymlinksInPath()
        let targetName = target.lastPathComponent
        let directory = target.deletingLastPathComponent()
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: [])
        else { return [] }
        return entries.compactMap { entry in
            guard isGanchoBackup(named: entry.lastPathComponent, for: targetName),
                let identity = regularFileIdentity(at: entry)
            else { return nil }
            return BackupSnapshot(url: entry, device: identity.device, inode: identity.inode)
        }
    }

    /// Best-effort deletion matching the snapshotted inode so swaps never delete another file.
    static func pruneBackups(_ backups: [BackupSnapshot]) {
        for backup in backups {
            guard let current = regularFileIdentity(at: backup.url),
                current.device == backup.device, current.inode == backup.inode
            else { continue }
            _ = unlink(backup.url.path)
        }
    }

    private static func regularFileIdentity(at url: URL) -> (device: UInt64, inode: UInt64)? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        #if canImport(Darwin)
            let device = UInt64(bitPattern: Int64(info.st_dev))
        #elseif canImport(Glibc)
            let device = UInt64(info.st_dev)
        #endif
        return (device: device, inode: UInt64(info.st_ino))
    }

    static func isGanchoBackup(named fileName: String, for targetName: String) -> Bool {
        let prefix = "\(targetName).gancho-backup-"
        guard fileName.hasPrefix(prefix) else { return false }
        // Keep empty segments so doubled or trailing hyphens never match.
        let parts = fileName.dropFirst(prefix.count)
            .split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return false }
        guard parts[0].count == 8, parts[0].allSatisfy(\.isASCIIDigit),
            parts[1].count == 6, parts[1].allSatisfy(\.isASCIIDigit)
        else { return false }
        if parts.count == 3 {
            let copy = parts[2]
            guard !copy.isEmpty, copy.allSatisfy(\.isASCIIDigit), !copy.hasPrefix("0"),
                Int(copy).map({ $0 >= 2 }) == true
            else { return false }
        }
        return true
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

extension Character {
    fileprivate var isASCIIDigit: Bool { isASCII && ("0"..."9").contains(self) }
}
