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
    }

    /// Saves the grant, enables the server and adds the entry to `configURL`.
    /// With no file to write, the caller shows the entry instead. If the file
    /// can't be written, the grant and the server go back to how they were.
    public func connect(
        configURL: URL?, command: String, storeDirectory: URL, now: Date = .now
    ) throws -> Result {
        let replacedID = try configURL.flatMap { url in
            try MCPClientConfigFile.grantID(in: MCPClientConfigFile.read(url))
        }

        var wasEnabled = false
        var previous: MCPClientGrant?
        var saved = newGrant(at: now)
        var config = try MCPServerConfig.update(in: storeDirectory) { config in
            wasEnabled = config.isEnabled
            config.isEnabled = true
            if let index = config.grants.firstIndex(where: { matches($0) }) {
                previous = config.grants[index]
                config.grants[index].contextPack = saved.contextPack
                config.grants[index].expiresAt = saved.expiresAt
                saved = config.grants[index]
            } else {
                config.grants.append(saved)
            }
        }

        let entry = MCPClientEntry(
            command: command, grant: saved.id.uuidString, storeDirectory: storeDirectory)
        guard let configURL else {
            return Result(config: config, grant: saved, entry: entry, backup: nil)
        }
        let backup: URL?
        do {
            backup = try MCPClientConfigFile.write(entry, to: configURL, now: now)
        } catch {
            try MCPServerConfig.update(in: storeDirectory) { config in
                if !wasEnabled { config.isEnabled = false }
                guard let index = config.grants.firstIndex(where: { $0.id == saved.id })
                else { return }
                if let previous {
                    config.grants[index].contextPack = previous.contextPack
                    config.grants[index].expiresAt = previous.expiresAt
                } else {
                    config.grants.remove(at: index)
                }
            }
            throw error
        }
        // The file no longer points at the grant it used before.
        if let replacedID, replacedID != saved.id {
            config = try MCPServerConfig.update(in: storeDirectory) { config in
                for index in config.grants.indices
                where config.grants[index].id == replacedID
                    && config.grants[index].clientName == client.displayName
                    && config.grants[index].revokedAt == nil
                {
                    config.grants[index].revokedAt = now
                }
            }
        }
        return Result(config: config, grant: saved, entry: entry, backup: backup)
    }

    private func newGrant(at now: Date) -> MCPClientGrant {
        MCPClientGrant(
            clientName: client.displayName, scope: scope, accessMode: accessMode,
            contextPack: MCPContextPack(
                name: board.name, boardID: board.id, boardName: board.name, timeScope: timeScope),
            createdAt: now, expiresAt: now.addingTimeInterval(lifetime))
    }

    private func matches(_ grant: MCPClientGrant) -> Bool {
        grant.revokedAt == nil && grant.clientName == client.displayName && grant.scope == scope
            && grant.accessMode == accessMode && grant.contextPack?.boardID == board.id
            && grant.contextPack?.timeScope == timeScope
    }
}

extension MCPClientGrant {
    /// Only board access is renewed. Reviewed selections are granted once, for
    /// the content the person saw.
    public var canRenew: Bool {
        revokedAt == nil && contextPack?.boardID != nil && contextPack?.clipIDs.isEmpty == true
    }
}
