import Darwin
import Foundation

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
        // The two read the same file, so access can't be given to only one.
        case .vscode: "VS Code / Copilot CLI"
        case .windsurf: "Windsurf"
        }
    }

    /// The client's JSON configuration file. Nil for a client set up with a
    /// command instead: Claude Code rewrites its file while it runs, and Codex
    /// uses TOML. Each variable is the client's own way to move its folder.
    public func configURL(
        homeDirectory: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        func folder(_ variable: String) -> URL? {
            environment[variable].flatMap {
                $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
            }
        }
        return switch self {
        case .claudeCode, .codex: nil
        case .claudeDesktop:
            homeDirectory.appendingPathComponent(
                "Library/Application Support/Claude/claude_desktop_config.json")
        case .cursor: homeDirectory.appendingPathComponent(".cursor/mcp.json")
        // `gemini mcp add` is not used: it replaces the `$VARIABLE` references of
        // the other servers with their values.
        case .geminiCLI:
            (folder("GEMINI_CLI_HOME") ?? homeDirectory)
                .appendingPathComponent(".gemini/settings.json")
        case .vscode:
            (folder("COPILOT_HOME") ?? homeDirectory.appendingPathComponent(".copilot"))
                .appendingPathComponent("mcp-config.json")
        case .windsurf: homeDirectory.appendingPathComponent(".codeium/windsurf/mcp_config.json")
        }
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

    /// The Terminal command that adds the server. Nil for a client with a file to write.
    public func setupCommand(for client: MCPClientKind) -> String? {
        var words: [String]
        switch client {
        case .claudeCode: words = ["claude", "mcp", "add", "--scope", "user", Self.serverName]
        case .codex: words = ["codex", "mcp", "add", Self.serverName]
        case .claudeDesktop, .cursor, .geminiCLI, .vscode, .windsurf: return nil
        }
        if let storeDirectory {
            words += ["--env", "\(Self.storeDirectoryKey)=\(storeDirectory)"]
        }
        let add = (words + ["--", command] + args).map(Self.shellQuoted).joined(separator: " ")
        // Claude Code's `add` refuses a name that exists. Codex's replaces it.
        return client == .claudeCode
            ? "claude mcp remove --scope user \(Self.serverName) 2>/dev/null; \(add)" : add
    }

    /// The text shown by `--print` and the macOS setup preview.
    public func setupText(for client: MCPClientKind) -> String {
        setupCommand(for: client) ?? json(for: client)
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

    static func merge(
        _ entry: MCPClientEntry, client: MCPClientKind, into existing: Data?
    ) throws -> Data {
        let root = try object(in: existing)
        var servers = try servers(in: root)
        // Keep what the person added to the entry, such as `disabled` or `tools`.
        var server = servers[MCPClientEntry.serverName] as? [String: Any] ?? [:]
        server["command"] = entry.command
        server["args"] = entry.args
        if client == .vscode {
            server["type"] = "stdio"
            server["tools"] = server["tools"] ?? ["*"]
        }
        var environment = server["env"] as? [String: Any] ?? [:]
        environment[MCPClientEntry.storeDirectoryKey] = entry.storeDirectory
        server["env"] = environment.isEmpty ? nil : environment
        if let existing, let current = servers[MCPClientEntry.serverName] as? NSDictionary,
            current.isEqual(to: server)
        {
            return existing
        }
        servers[MCPClientEntry.serverName] = server
        guard let existing, !root.isEmpty else {
            return Data((try JSONTextEdit.render([serversKey: servers]) + "\n").utf8)
        }
        let edited = try JSONTextEdit.setting(
            server, at: [serversKey, MCPClientEntry.serverName], in: existing)
        // The edit works on text, so the result is checked before it replaces anything.
        var expected = root
        expected[serversKey] = servers
        guard NSDictionary(dictionary: try object(in: edited)).isEqual(to: expected)
        else { throw MCPClientConfigError.unexpectedFormat }
        return edited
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

    /// Returns the backup of `existing`, which is what ``read(_:)`` returned, or
    /// nil when there was no file or nothing changed.
    static func write(
        _ entry: MCPClientEntry, client: MCPClientKind, replacing existing: Data?, to url: URL,
        now: Date, onStaged: () throws -> Void = {}
    ) throws -> URL? {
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
        do {
            try publish(merged, as: target, permissions: permissions(of: target)) {
                try onStaged()
                // The client may have saved its own change since `existing` was read.
                guard try read(url) == existing else { throw MCPClientConfigError.writeFailed }
            }
        } catch {
            if let backup { try? FileManager.default.removeItem(at: backup) }
            throw error
        }
        return backup
    }

    /// The backups Gancho made of this exact file, newest first. Links and
    /// folders don't count.
    static func backups(of url: URL) -> [URL] {
        let target = url.resolvingSymlinksInPath()
        let prefix = "\(target.lastPathComponent).gancho-backup-"
        let files =
            try? FileManager.default.contentsOfDirectory(
                at: target.deletingLastPathComponent(),
                includingPropertiesForKeys: nil)
        return (files ?? []).compactMap { file -> (url: URL, date: Date)? in
            let name = file.lastPathComponent
            guard name.hasPrefix(prefix),
                name.dropFirst(prefix.count)
                    .wholeMatch(of: /[0-9]{8}-[0-9]{6}(-([2-9]|[1-9][0-9]+))?/) != nil,
                let values = try? file.resourceValues(
                    forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                values.isRegularFile == true, let date = values.contentModificationDate
            else { return nil }
            return (file, date)
        }
        .sorted { $0.date > $1.date }.map(\.url)
    }

    /// Deletes older backups, because they hold credentials. One goes only when
    /// the file or a newer backup that stays has everything in it. `latest` stays,
    /// or without it the newest one that has something.
    static func pruneBackups(_ older: [URL], of url: URL, keeping latest: URL?) {
        guard let current = try? contents(of: read(url)) else { return }
        let backups = ([latest].compactMap(\.self) + older).compactMap { backup in
            (try? contents(of: Data(contentsOf: backup))).map { (url: backup, contents: $0) }
        }
        let stays = latest ?? (backups.first { !$0.contents.isEmpty } ?? backups.first)?.url
        var sources = [current] + backups.filter { $0.url == stays }.map(\.contents)
        for backup in backups where backup.url != stays {
            let isCovered = backup.contents.allSatisfy { item in
                sources.contains { $0[item.key] == item.value }
            }
            if isCovered {
                // Unlike `removeItem`, this never deletes a folder.
                unlink(backup.url.path)
            } else {
                sources.append(backup.contents)
            }
        }
    }

    /// What is not Gancho's: each other server, and the name of each other
    /// setting, whose value changes in normal use.
    private static func contents(of data: Data?) throws -> [[String]: NSObject] {
        var root = try object(in: data)
        var servers = try servers(in: root)
        root[serversKey] = nil
        servers[MCPClientEntry.serverName] = nil
        var contents: [[String]: NSObject] = [:]
        for key in root.keys { contents[[key]] = NSNull() }
        for (name, server) in servers { contents[[serversKey, name]] = server as? NSObject }
        return contents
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

    private static func publish(
        _ data: Data, as url: URL, permissions: Int, check: () throws -> Void = {}
    ) throws {
        let staged = try PrivateFilePermissions.stage(data, for: url)
        do {
            try check()
            try FileManager.default.setAttributes(
                [.posixPermissions: permissions], ofItemAtPath: staged.path)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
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
