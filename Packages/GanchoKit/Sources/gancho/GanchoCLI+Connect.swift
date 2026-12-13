import Foundation
import GanchoKit

/// Testable core for `gancho connect` — resolves the board, validates any
/// pre-existing client JSON before touching `mcp-config.json`, creates or
/// renews a matching minimal grant, and writes or prints the client entry.
enum CLIConnect {
    struct Outcome: Sendable, Equatable {
        let client: MCPClientKind
        let grant: MCPClientGrant
        let entry: MCPClientEntry
        let printedJSON: String?
        let writtenURL: URL?
        let backupURL: URL?
    }

    struct Request: Sendable, Equatable {
        let client: MCPClientKind
        let boardID: UUID
        let rawBoard: String
        let policy: Policy
        let printOnly: Bool
        let configURL: URL
    }

    struct Policy: Sendable, Equatable {
        let scope: MCPAccessScope
        let accessMode: MCPAccessMode
        let timeScope: MCPTimeScope
        let expiryHours: Int
    }

    enum Failure: Error, Sendable, Equatable {
        case usage
        case boardNotFound(String)
        case invalidScope(String)
        case invalidTimeScope(String)
        case invalidExpiryHours(String)

        var message: String {
            switch self {
            case .usage:
                let validClients = MCPClientKind.allCases.map(\.rawValue).joined(separator: "|")
                return "usage: gancho connect --client \(validClients) --board <board-id> "
                    + "[--scope metadata|boards|all] [--read-write] "
                    + "[--time last-hour|last-day|last-week|last-month|all-time] "
                    + "[--expires-hours N] [--print] [--config <path>]"
            case .boardNotFound(let raw):
                return "No board with id \(raw). Run `gancho boards --json` first."
            case .invalidScope(let raw):
                return "Invalid --scope value: \(raw). Use metadata, boards, or all."
            case .invalidTimeScope(let raw):
                return "Invalid --time value: \(raw). Use last-hour, last-day, "
                    + "last-week, last-month, or all-time."
            case .invalidExpiryHours(let raw):
                return "Invalid --expires-hours value: \(raw). Use an integer between 1 and 8760."
            }
        }
    }

    /// Parses and validates CLI arguments before opening the encrypted store.
    static func parseRequest(_ args: [String]) throws -> Request {
        let options = CLIOptions(args)
        guard
            let rawClient = options.value("client"),
            let client = MCPClientKind(rawValue: rawClient.lowercased()),
            let rawBoard = options.value("board"),
            let boardID = UUID(uuidString: rawBoard)
        else {
            throw Failure.usage
        }
        let policy = try parsePolicy(options)
        let printOnly = options.flag("print")
        let configURL =
            options.value("config").map { URL(fileURLWithPath: $0) }
            ?? client.defaultConfigURL()
        return Request(
            client: client,
            boardID: boardID,
            rawBoard: rawBoard,
            policy: policy,
            printOnly: printOnly,
            configURL: configURL)
    }

    static func execute(
        args: [String],
        boards: [Pinboard],
        storeDirectory: URL,
        executablePath: String,
        now: Date = .now
    ) throws -> Outcome {
        let request = try parseRequest(args)
        return try execute(
            request: request,
            boards: boards,
            storeDirectory: storeDirectory,
            executablePath: executablePath,
            now: now)
    }

    static func execute(
        request: Request,
        boards: [Pinboard],
        storeDirectory: URL,
        executablePath: String,
        now: Date = .now
    ) throws -> Outcome {
        guard let board = boards.first(where: { $0.id == request.boardID }) else {
            throw Failure.boardNotFound(request.rawBoard)
        }

        if !request.printOnly, FileManager.default.fileExists(atPath: request.configURL.path) {
            let existing = try Data(contentsOf: request.configURL)
            let probe = MCPClientEntry(command: executablePath, grantID: UUID())
            _ = try MCPClientConfigWriter.merge(
                existingData: existing, entry: probe, containerKey: request.client.serversKey)
        }

        let expiry = now.addingTimeInterval(Double(request.policy.expiryHours) * 60 * 60)
        let upserted = try upsertGrant(
            in: storeDirectory,
            request: request,
            board: board,
            now: now,
            expiresAt: expiry)
        let entry = MCPClientEntry(command: executablePath, grantID: upserted.grant.id)

        if request.printOnly {
            return Outcome(
                client: request.client,
                grant: upserted.grant,
                entry: entry,
                printedJSON: entry.previewJSON(containerKey: request.client.serversKey) + "\n",
                writtenURL: nil,
                backupURL: nil)
        }

        let backupURL: URL?
        do {
            backupURL = try MCPClientConfigWriter.write(
                entry: entry, to: request.configURL, containerKey: request.client.serversKey)
        } catch {
            rollback(upserted, in: storeDirectory)
            throw error
        }
        return Outcome(
            client: request.client,
            grant: upserted.grant,
            entry: entry,
            printedJSON: nil,
            writtenURL: request.configURL,
            backupURL: backupURL)
    }

    private struct UpsertResult {
        let grant: MCPClientGrant
        let createdNew: Bool
        let previousEnabled: Bool
        let previousExpiry: Date?
    }

    private static func parsePolicy(_ options: CLIOptions) throws -> Policy {
        let rawScope = options.value("scope", default: MCPAccessScope.metadata.rawValue)
        guard let scope = MCPAccessScope(rawValue: rawScope) else {
            throw Failure.invalidScope(rawScope)
        }
        let rawTimeScope = options.value("time", default: MCPTimeScope.lastWeek.rawValue)
        guard let timeScope = MCPTimeScope(rawValue: rawTimeScope) else {
            throw Failure.invalidTimeScope(rawTimeScope)
        }
        guard let hours = options.int("expires-hours", in: 1...(24 * 365), default: 168) else {
            throw Failure.invalidExpiryHours(options.value("expires-hours") ?? "")
        }
        let readWrite = options.flag("read-write") || options.flag("write")
        return Policy(
            scope: scope,
            accessMode: readWrite ? .readWrite : .readOnly,
            timeScope: timeScope,
            expiryHours: hours)
    }

    private static func upsertGrant(
        in directory: URL,
        request: Request,
        board: Pinboard,
        now: Date,
        expiresAt: Date
    ) throws -> UpsertResult {
        let client = request.client
        let policy = request.policy
        let enableServer = !request.printOnly
        var result: UpsertResult?
        try MCPServerConfig.update(in: directory) { config in
            let previousEnabled = config.isEnabled
            if enableServer {
                config.isEnabled = true
            }
            if let existingIndex = config.grants.firstIndex(where: { grant in
                grant.revokedAt == nil
                    && grant.clientName == client.displayName
                    && grant.scope == policy.scope
                    && grant.accessMode == policy.accessMode
                    && grant.contextPack?.boardID == board.id
                    && grant.contextPack?.timeScope == policy.timeScope
            }) {
                let previousExpiry = config.grants[existingIndex].expiresAt
                config.grants[existingIndex].expiresAt = expiresAt
                config.grants[existingIndex].contextPack?.boardName = board.name
                config.grants[existingIndex].contextPack?.name = board.name
                result = UpsertResult(
                    grant: config.grants[existingIndex],
                    createdNew: false,
                    previousEnabled: previousEnabled,
                    previousExpiry: previousExpiry)
            } else {
                let created = MCPClientGrant(
                    clientName: client.displayName,
                    scope: policy.scope,
                    accessMode: policy.accessMode,
                    contextPack: MCPContextPack(
                        name: board.name,
                        boardID: board.id,
                        boardName: board.name,
                        timeScope: policy.timeScope),
                    createdAt: now,
                    expiresAt: expiresAt)
                config.grants.append(created)
                result = UpsertResult(
                    grant: created,
                    createdNew: true,
                    previousEnabled: previousEnabled,
                    previousExpiry: nil)
            }
        }
        guard let result else {
            throw MCPClientConfigError.writeFailed
        }
        return result
    }

    private static func rollback(_ upserted: UpsertResult, in directory: URL) {
        _ = try? MCPServerConfig.update(in: directory) { config in
            config.isEnabled = upserted.previousEnabled
            if upserted.createdNew {
                config.grants.removeAll { $0.id == upserted.grant.id }
            } else if let previousExpiry = upserted.previousExpiry,
                let index = config.grants.firstIndex(where: { $0.id == upserted.grant.id })
            {
                config.grants[index].expiresAt = previousExpiry
            }
        }
    }
}

extension GanchoCLI {
    static func runConnect(_ args: [String]) async throws {
        let request: CLIConnect.Request
        do {
            request = try CLIConnect.parseRequest(args)
        } catch let failure as CLIConnect.Failure {
            printErr(failure.message)
            exit(2)
        }
        let store = try openStore()
        let boards = try await store.pinboards()
        let executable = MCPClientEntry.resolvedExecutablePath(
            executableURL: Bundle.main.executableURL)
        let outcome: CLIConnect.Outcome
        do {
            outcome = try CLIConnect.execute(
                request: request,
                boards: boards,
                storeDirectory: storeDirectory(),
                executablePath: executable)
        } catch let failure as CLIConnect.Failure {
            printErr(failure.message)
            exit(2)
        }

        if let printedJSON = outcome.printedJSON {
            printData(Data(printedJSON.utf8))
            return
        }
        printRow(
            "Connected \(outcome.client.displayName) with grant \(outcome.grant.id.uuidString).")
        if let writtenURL = outcome.writtenURL {
            printRow("Updated \(writtenURL.path).")
        }
        if let backupURL = outcome.backupURL {
            printRow("Saved backup at \(backupURL.path).")
        }
    }
}
