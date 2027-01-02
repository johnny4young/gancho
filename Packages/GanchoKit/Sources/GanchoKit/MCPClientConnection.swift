import Foundation

/// One client, and exactly what it may reach. Shared by the app and the CLI.
public struct MCPClientConnection: Sendable {
    public var client: MCPClientKind
    public var board: Pinboard
    public var scope: MCPAccessScope
    public var accessMode: MCPAccessMode
    public var timeScope: MCPTimeScope
    public var lifetime: TimeInterval

    public init(
        client: MCPClientKind, board: Pinboard, scope: MCPAccessScope = .metadata,
        accessMode: MCPAccessMode = .readOnly, timeScope: MCPTimeScope = .lastWeek,
        lifetime: TimeInterval
    ) {
        self.client = client
        self.board = board
        self.scope = scope
        self.accessMode = accessMode
        self.timeScope = timeScope
        self.lifetime = lifetime
    }

    public struct Result: Sendable {
        public let config: MCPServerConfig
        public let grant: MCPClientGrant
        public let entry: MCPClientEntry
        /// The client's previous file, when there was one and it changed.
        public let backup: URL?
        /// The server was off, so other valid grants work again too.
        public let turnedServerOn: Bool
    }

    /// Saves the grant, enables the server and adds the entry to `configURL`.
    /// With no file to write, the caller shows the entry instead. Either
    /// everything is saved or nothing is.
    public func connect(
        configURL: URL?, command: String, storeDirectory: URL, now: Date = .now
    ) throws -> Result {
        try connect(
            configURL: configURL, command: command, storeDirectory: storeDirectory, now: now,
            restore: MCPClientConfigFile.restore)
    }

    func connect(
        configURL: URL?, command: String, storeDirectory: URL, now: Date,
        restore: (Data?, URL) throws -> Void
    ) throws -> Result {
        var existing: Data?
        var grant = newGrant(at: now)
        var turnedServerOn = false
        var backup: URL?
        var olderBackups: [URL] = []
        var wroteFile = false
        func entry() -> MCPClientEntry {
            MCPClientEntry(
                command: command, grant: grant.id.uuidString, storeDirectory: storeDirectory)
        }

        do {
            // The client's file is written before the policy is saved, so a
            // failed write leaves no grant behind.
            let config = try MCPServerConfig.update(in: storeDirectory) { config in
                existing = try configURL.flatMap(MCPClientConfigFile.read)
                let currentID = try MCPClientConfigFile.grantID(in: existing)
                turnedServerOn = !config.isEnabled
                config.isEnabled = true
                let current = config.grants.firstIndex {
                    $0.id == currentID && $0.revokedAt == nil
                        && $0.clientName == client.displayName
                }
                if let current, hasSameAccess(config.grants[current]) {
                    config.grants[current].contextPack = grant.contextPack
                    config.grants[current].expiresAt = grant.expiresAt
                    grant = config.grants[current]
                } else {
                    // The file stops using this grant.
                    if let current { config.grants[current].revokedAt = now }
                    config.grants.append(grant)
                }
                if let configURL {
                    olderBackups = MCPClientConfigFile.backups(of: configURL)
                    backup = try MCPClientConfigFile.write(
                        entry(), client: client, replacing: existing, to: configURL, now: now)
                    wroteFile = true
                }
            }
            if let configURL, backup != nil {
                MCPClientConfigFile.removeBackups(
                    olderBackups, of: configURL, replacedBy: grant.id)
            }
            return Result(
                config: config, grant: grant, entry: entry(), backup: backup,
                turnedServerOn: turnedServerOn)
        } catch {
            // A failed restore keeps the backup: it is then the only copy of
            // the previous file.
            if wroteFile, let configURL, (try? restore(existing, configURL)) != nil,
                let backup
            {
                try? FileManager.default.removeItem(at: backup)
            }
            throw error
        }
    }

    private func newGrant(at now: Date) -> MCPClientGrant {
        MCPClientGrant(
            clientName: client.displayName, scope: scope, accessMode: accessMode,
            contextPack: MCPContextPack(
                name: board.name, boardID: board.id, boardName: board.name, timeScope: timeScope),
            createdAt: now, expiresAt: now.addingTimeInterval(lifetime))
    }

    private func hasSameAccess(_ grant: MCPClientGrant) -> Bool {
        grant.scope == scope && grant.accessMode == accessMode
            && grant.contextPack?.boardID == board.id
            && grant.contextPack?.timeScope == timeScope
            && grant.contextPack?.clipIDs.isEmpty == true
    }
}

extension MCPClientGrant {
    /// Only board access is renewed. Reviewed selections are granted once, for
    /// the content the person saw.
    public var canRenew: Bool {
        revokedAt == nil && contextPack?.boardID != nil && contextPack?.clipIDs.isEmpty == true
    }
}
