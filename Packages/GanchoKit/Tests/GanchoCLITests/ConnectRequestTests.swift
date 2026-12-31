import Foundation
import GanchoKit
import Testing

@testable import gancho

@Suite("gancho connect arguments")
struct ConnectRequestTests {
    private let board = UUID().uuidString

    @Test("The defaults are the narrowest access")
    func defaults() throws {
        let request = try ConnectRequest(["--client", "cursor", "--board", board])
        #expect(request.scope == .metadata)
        #expect(request.accessMode == .readOnly)
        #expect(request.timeScope == .lastWeek)
        #expect(request.expiryHours == 168)
        #expect(request.configURL == MCPClientKind.cursor.configURL())
    }

    @Test("New clients resolve their expected default config location")
    func newClientDefaults() throws {
        let codex = try ConnectRequest(["--client", "codex", "--board", board])
        #expect(codex.client == .codex)
        #expect(codex.configURL == nil)

        let gemini = try ConnectRequest(["--client", "gemini-cli", "--board", board])
        #expect(gemini.client == .geminiCLI)
        #expect(gemini.configURL == MCPClientKind.geminiCLI.configURL())
        #expect(gemini.configURL?.path.hasSuffix("/.gemini/settings.json") == true)

        let vscode = try ConnectRequest(["--client", "vscode", "--board", board])
        #expect(vscode.client == .vscode)
        #expect(vscode.configURL == MCPClientKind.vscode.configURL())
        #expect(vscode.configURL?.path.hasSuffix("/.copilot/mcp-config.json") == true)
    }

    @Test("Command-only clients and --print never get a file to write")
    func nothingToWrite() throws {
        #expect(
            try ConnectRequest(["--client", "claude-code", "--board", board]).configURL == nil)
        #expect(
            try ConnectRequest(["--client", "codex", "--board", board]).configURL == nil)
        #expect(
            try ConnectRequest(["--client", "cursor", "--board", board, "--print"]).configURL
                == nil)
    }

    @Test("Usage text lists every supported client raw value")
    func usageListsAllClients() {
        let usage = GanchoCLI.usageText
        for client in MCPClientKind.allCases {
            #expect(usage.contains(client.rawValue))
        }
    }

    @Test("--config is refused for command-only clients")
    func refusesConfigForCommandOnlyClients() {
        for client in ["claude-code", "codex"] {
            #expect(throws: ConnectRequest.Invalid.self) {
                try ConnectRequest([
                    "--client", client, "--board", board, "--config", "/tmp/mcp.json"
                ])
            }
        }
    }

    @Test(
        "A mistyped argument is refused, so the client's real file is never written by accident",
        arguments: [
            ["--config=/tmp/mcp.json"], ["--config"], ["--confg", "/tmp/mcp.json"], ["extra"],
            ["--read-write"], ["--scope", "everything"], ["--expires-hours", "99999"],
            ["--print", "--config", "/tmp/mcp.json"]
        ])
    func refusesMistakes(extra: [String]) {
        #expect(throws: ConnectRequest.Invalid.self) {
            try ConnectRequest(["--client", "cursor", "--board", board] + extra)
        }
    }
}
