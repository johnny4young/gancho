import Foundation
import GanchoKit
import Testing

@testable import GanchoMCP

@Suite("MCP server — handshake, tools/list, tools/call, opt-in gate")
struct MCPServerTests {
    private func server(enabled: Bool) async throws -> MCPServer {
        let store = try MCPTestStore.make()
        try await store.seedFixtures()
        let runner = MCPToolRunner(store: store, scope: .all, accessMode: .readWrite)
        return MCPServer(runner: runner, isEnabled: enabled)
    }

    @Test("initialize echoes the client protocol version and identifies the server")
    func initialize() async throws {
        let server = try await server(enabled: true)
        let response = await server.handle(
            JSONRPCRequest(
                id: .int(1), method: "initialize",
                params: .object(["protocolVersion": .string("2025-03-26")])))
        #expect(response?.result?["protocolVersion"]?.stringValue == "2025-03-26")
        #expect(response?.result?["serverInfo"]?["name"]?.stringValue == "gancho")
    }

    @Test("notifications get no response")
    func notification() async throws {
        let server = try await server(enabled: true)
        let response = await server.handle(
            JSONRPCRequest(id: nil, method: "notifications/initialized", params: nil))
        #expect(response == nil)
    }

    @Test("ping replies with an empty object")
    func ping() async throws {
        let server = try await server(enabled: true)
        let response = await server.handle(JSONRPCRequest(id: .int(2), method: "ping", params: nil))
        #expect(response?.result == .object([:]))
    }

    @Test("unknown method is method-not-found")
    func unknownMethod() async throws {
        let server = try await server(enabled: true)
        let response = await server.handle(
            JSONRPCRequest(id: .int(3), method: "frobnicate", params: nil))
        #expect(response?.error?.code == -32601)
    }

    @Test("enabled server advertises all five tools")
    func toolsListEnabled() async throws {
        let server = try await server(enabled: true)
        let response = await server.handle(
            JSONRPCRequest(id: .int(4), method: "tools/list", params: nil))
        let tools = response?.result?["tools"]?.arrayValue
        #expect(tools?.count == 5)
        let names = (tools ?? []).compactMap { $0["name"]?.stringValue }
        #expect(names.contains("list_boards"))
    }

    @Test("read-only client does not advertise the mutating tool")
    func toolsListReadOnly() async throws {
        let store = try MCPTestStore.make()
        let grant = MCPClientGrant(
            clientName: "Read only",
            scope: .all,
            accessMode: .readOnly,
            contextPack: MCPContextPack(
                name: "Favorites", boardID: Pinboard.favoritesID))
        let runner = MCPToolRunner(store: store, grantProvider: { .active(grant) })
        let server = MCPServer(runner: runner, isEnabled: true)

        let response = await server.handle(
            JSONRPCRequest(id: .int(40), method: "tools/list", params: nil))
        let names = (response?.result?["tools"]?.arrayValue ?? [])
            .compactMap { $0["name"]?.stringValue }

        #expect(names.count == 4)
        #expect(!names.contains("create_pin"))
    }

    @Test("revoked live client advertises zero tools")
    func toolsListRevoked() async throws {
        let store = try MCPTestStore.make()
        let grant = MCPClientGrant(
            clientName: "Revoked",
            contextPack: MCPContextPack(
                name: "Favorites", boardID: Pinboard.favoritesID),
            revokedAt: .now)
        let runner = MCPToolRunner(store: store, grantProvider: { .revoked(grant) })
        let server = MCPServer(runner: runner, isEnabled: true)

        let response = await server.handle(
            JSONRPCRequest(id: .int(41), method: "tools/list", params: nil))

        #expect(response?.result?["tools"]?.arrayValue?.isEmpty == true)
    }

    @Test("tools/call routes to the runner and returns content")
    func toolsCall() async throws {
        let server = try await server(enabled: true)
        let response = await server.handle(
            JSONRPCRequest(
                id: .int(5), method: "tools/call",
                params: .object([
                    "name": .string("search_clips"),
                    "arguments": .object(["query": .string("alpha")])
                ])))
        #expect(response?.result?["isError"]?.boolValue == false)
        let text = response?.result?["content"]?.arrayValue?.first?["text"]?.stringValue ?? "{}"
        let parsed = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        #expect(parsed["count"]?.intValue == 2)
    }

    // MARK: - Opt-in gate

    @Test("disabled server advertises zero tools")
    func toolsListDisabled() async throws {
        let server = try await server(enabled: false)
        let response = await server.handle(
            JSONRPCRequest(id: .int(1), method: "tools/list", params: nil))
        #expect(response?.result?["tools"]?.arrayValue?.isEmpty == true)
    }

    @Test("disabled server refuses tools/call")
    func toolsCallDisabled() async throws {
        let server = try await server(enabled: false)
        let response = await server.handle(
            JSONRPCRequest(
                id: .int(2), method: "tools/call",
                params: .object([
                    "name": .string("search_clips"),
                    "arguments": .object(["query": .string("alpha")])
                ])))
        #expect(response?.result?["isError"]?.boolValue == true)
    }

    // MARK: - stdio framing

    @Test("stdio transport parses a line and flags malformed JSON")
    func stdioLines() async throws {
        let server = try await server(enabled: true)
        let transport = MCPStdioTransport(server: server)
        let ok = await transport.response(forLine: #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
        #expect(ok?.result == .object([:]))
        let bad = await transport.response(forLine: "this is not json")
        #expect(bad?.error?.code == -32700)
        #expect(bad?.id == .null)
    }

    @Test("JSON that is not a request is refused with its id echoed")
    func invalidRequestEchoesID() async throws {
        let transport = MCPStdioTransport(server: try await server(enabled: true))

        let missingMethod = await transport.response(forLine: #"{"jsonrpc":"2.0","id":7}"#)
        #expect(missingMethod?.error == .invalidRequest)
        #expect(missingMethod?.id == .int(7))

        let batch = await transport.response(
            forLine: #"[{"jsonrpc":"2.0","id":1,"method":"ping"}]"#)
        #expect(batch?.error == .invalidRequest)
        #expect(batch?.id == .null)

        let objectID = await transport.response(forLine: #"{"jsonrpc":"2.0","id":{"nested":1}}"#)
        #expect(objectID?.error == .invalidRequest)
        #expect(objectID?.id == .null)

        let arrayID = await transport.response(forLine: #"{"jsonrpc":"2.0","id":[1]}"#)
        #expect(arrayID?.error == .invalidRequest)
        #expect(arrayID?.id == .null)

        let boolID = await transport.response(forLine: #"{"jsonrpc":"2.0","id":true}"#)
        #expect(boolID?.error == .invalidRequest)
        #expect(boolID?.id == .null)

        for malformed in [
            #"{"jsonrpc":"2.0","id":{"nested":1},"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":[1],"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":true,"method":"ping"}"#
        ] {
            let reply = await transport.response(forLine: malformed)
            #expect(reply?.error == .invalidRequest)
            #expect(reply?.id == .null)
        }
    }

    @Test(
        "stdio run() skips blank lines, emits compact single-line replies, drops notifications, and stops on EOF"
    )
    func stdioRunFramingEndToEnd() async throws {
        let transport = MCPStdioTransport(server: try await server(enabled: true))
        let inPipe = Pipe()
        let outPipe = Pipe()

        let wireInput = [
            "",
            "   ",
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":"req-2","method":"ping"}"#,
            ""
        ].joined(separator: "\n")

        try inPipe.fileHandleForWriting.write(contentsOf: Data(wireInput.utf8))
        try inPipe.fileHandleForWriting.close()

        await transport.run(
            input: inPipe.fileHandleForReading, output: outPipe.fileHandleForWriting)
        try outPipe.fileHandleForWriting.close()

        let rawOutput = try outPipe.fileHandleForReading.readToEnd() ?? Data()
        let text = try #require(String(bytes: rawOutput, encoding: .utf8))
        #expect(text.hasSuffix("\n"))
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
        // Exactly two replies (notifications emit zero bytes; blank lines are skipped).
        #expect(lines.count == 2)
        for (index, line) in lines.enumerated() {
            let decoded = try JSONDecoder().decode(
                JSONValue.self, from: Data(line.utf8))
            #expect(decoded["result"] == .object([:]))
            #expect(decoded["id"] == (index == 0 ? .int(1) : .string("req-2")))
        }
    }
}
