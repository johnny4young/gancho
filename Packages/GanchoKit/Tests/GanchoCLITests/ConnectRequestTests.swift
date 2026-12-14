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

    @Test("Claude Code and --print never get a file to write")
    func nothingToWrite() throws {
        #expect(
            try ConnectRequest(["--client", "claude-code", "--board", board]).configURL == nil)
        #expect(
            try ConnectRequest(["--client", "cursor", "--board", board, "--print"]).configURL
                == nil)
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
