import Foundation
import GanchoKit

extension MCPClientKind {
    /// The `--client` values, as the help text and the shell completions show them.
    static let choices = allCases.map(\.rawValue).joined(separator: "|")
}

/// The validated arguments of `gancho connect`.
struct ConnectRequest: Equatable {
    struct Invalid: Error, Equatable { let message: String }

    static let usage =
        "usage: gancho connect --client \(MCPClientKind.choices) "
        + "--board <board-id> [--scope metadata|boards|all] [--write] "
        + "[--time last-hour|last-day|last-week|last-month|all-time] "
        + "[--expires-hours N] [--print | --config <path>]"

    let client: MCPClientKind
    let boardID: UUID
    let scope: MCPAccessScope
    let accessMode: MCPAccessMode
    let timeScope: MCPTimeScope
    let expiryHours: Int
    /// Nil when the entry is printed instead of written.
    let configURL: URL?

    init(_ args: [String]) throws {
        let options = CLIOptions(args)
        let known = ["client", "board", "scope", "time", "expires-hours", "config"]
        // This command edits another app's file, so a typo must not be skipped.
        if let problem = options.problem(values: known, switches: ["write", "print"]) {
            throw Invalid(message: "\(problem)\n\(Self.usage)")
        }
        guard let client = options.value("client").flatMap(MCPClientKind.init(rawValue:)),
            let boardID = options.value("board").flatMap(UUID.init(uuidString:))
        else { throw Invalid(message: Self.usage) }
        let rawScope = options.value("scope", default: MCPAccessScope.metadata.rawValue)
        guard let scope = MCPAccessScope(rawValue: rawScope) else {
            throw Invalid(message: "Invalid --scope value: \(rawScope).\n\(Self.usage)")
        }
        let rawTime = options.value("time", default: MCPTimeScope.lastWeek.rawValue)
        guard let timeScope = MCPTimeScope(rawValue: rawTime) else {
            throw Invalid(message: "Invalid --time value: \(rawTime).\n\(Self.usage)")
        }
        guard let hours = options.int("expires-hours", in: 1...(24 * 365), default: 168) else {
            throw Invalid(message: "Invalid --expires-hours value. Use 1 to 8760.")
        }
        let path = options.value("config")
        guard path == nil || (!options.flag("print") && client.configURL() != nil) else {
            throw Invalid(message: "--config can't be used here, because no file is written.")
        }

        self.client = client
        self.boardID = boardID
        self.scope = scope
        accessMode = options.flag("write") ? .readWrite : .readOnly
        self.timeScope = timeScope
        expiryHours = hours
        configURL =
            options.flag("print")
            ? nil : path.map { URL(fileURLWithPath: $0) } ?? client.configURL()
    }
}

extension GanchoCLI {
    static func runConnect(_ args: [String]) async throws {
        let request: ConnectRequest
        do {
            request = try ConnectRequest(args)
        } catch let error as ConnectRequest.Invalid {
            for line in error.message.split(separator: "\n") { printErr(String(line)) }
            exit(2)
        }
        guard let command = Bundle.main.executableURL?.resolvingSymlinksInPath().path else {
            printErr("Can't find the path of this gancho binary.")
            exit(1)
        }
        guard
            let board = try await openStore().pinboards().first(where: { $0.id == request.boardID })
        else {
            printErr("No board with id \(request.boardID). Run `gancho boards --json` first.")
            exit(2)
        }
        let connection = MCPClientConnection(
            client: request.client, board: board, scope: request.scope,
            accessMode: request.accessMode, timeScope: request.timeScope,
            lifetime: Double(request.expiryHours) * 60 * 60)
        let result: MCPClientConnection.Result
        do {
            result = try connection.connect(
                configURL: request.configURL, command: command, storeDirectory: storeDirectory())
        } catch MCPClientConfigError.unexpectedFormat {
            printErr(
                "\(request.configURL?.path ?? "The file") isn't the JSON Gancho expects. "
                    + "Nothing was changed.")
            exit(1)
        }

        if result.turnedServerOn {
            printErr("Local agent access is now on for every client with a valid grant.")
        }
        guard let configURL = request.configURL else {
            if request.client == .codex {
                printErr(
                    "This replaces Gancho's settings in Codex. To keep them, change only --grant in config.toml."
                )
            }
            // Only the entry goes to stdout, so it can be piped.
            printData(Data(result.entry.setupText(for: request.client).utf8))
            return
        }
        printRow("Connected \(request.client.displayName) with grant \(result.grant.id).")
        printRow("Updated \(configURL.path). Restart \(request.client.displayName) to use it.")
        if let backup = result.backup {
            printRow(
                "Saved the previous file as \(backup.path). "
                    + "It may contain credentials from other MCP servers.")
        }
    }
}
