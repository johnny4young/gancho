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

    @Test("initialize echoes a supported version and identifies the server")
    func initialize() async throws {
        let server = try await server(enabled: true)
        let response = await server.handle(
            JSONRPCRequest(
                id: .int(1), method: "initialize",
                params: .object(["protocolVersion": .string("2025-06-18")])))
        #expect(response?.result?["protocolVersion"]?.stringValue == "2025-06-18")
        #expect(response?.result?["serverInfo"]?["name"]?.stringValue == "gancho")
        #expect(
            response?.result?["serverInfo"]?["version"]?.stringValue
                == MCPServer.defaultServerVersion)
    }

    @Test(
        "initialize answers only revisions that have a handshake",
        arguments: [
            (nil, "2025-11-25"), ("2024-11-05", "2024-11-05"), ("2025-06-18", "2025-06-18"),
            ("2025-11-25", "2025-11-25"), ("2025-03-26", "2024-11-05"),
            ("2026-07-28", "2025-11-25"), (String(repeating: "9", count: 500), "2025-11-25")
        ] as [(String?, String)])
    func initializeNegotiation(requested: String?, answered: String) async throws {
        let server = try await server(enabled: true)
        let response = await server.handle(
            JSONRPCRequest(
                id: .int(10), method: "initialize",
                params: requested.map { .object(["protocolVersion": .string($0)]) }))
        #expect(response?.result?["protocolVersion"]?.stringValue == answered)
    }

    private static let supported = ["2026-07-28", "2025-11-25", "2025-06-18", "2024-11-05"]

    @Test("every handshake revision discovery lists works in initialize and in _meta")
    func listedVersionsAgree() async throws {
        let server = try await server(enabled: true)
        for version in Self.supported.dropFirst() {
            let initialized = await server.handle(
                JSONRPCRequest(
                    id: .int(1), method: "initialize",
                    params: .object(["protocolVersion": .string(version)])))
            #expect(initialized?.result?["protocolVersion"]?.stringValue == version)
            let listed = await server.handle(
                JSONRPCRequest(
                    id: .int(2), method: "tools/list",
                    params: stateless(version: .string(version), capabilities: nil)))
            #expect(listed?.result?["tools"]?.arrayValue?.count == 5)
            #expect(listed?.result?["resultType"] == nil)
        }
    }

    /// `params` of a stateless request; `nil` leaves that `_meta` field out.
    private func stateless(
        version: JSONValue? = .string("2026-07-28"), capabilities: JSONValue? = .object([:]),
        _ params: [String: JSONValue] = [:]
    ) -> JSONValue {
        var meta: [String: JSONValue] = [:]
        meta["io.modelcontextprotocol/protocolVersion"] = version
        meta["io.modelcontextprotocol/clientCapabilities"] = capabilities
        return .object(params.merging(["_meta": .object(meta)]) { _, new in new })
    }

    @Test("server/discover answers the same whatever the access state")
    func serverDiscover() async throws {
        let store = try MCPTestStore.make()
        let grant = MCPClientGrant(
            clientName: "Secret client",
            contextPack: MCPContextPack(name: "Secret pack", boardID: Pinboard.favoritesID))
        var results: [JSONValue] = []
        for (enabled, resolution) in [
            (true, MCPGrantResolution.active(grant)), (true, .revoked(grant)),
            (true, .missing), (false, .disabled(grant))
        ] {
            let runner = MCPToolRunner(store: store, grantProvider: { resolution })
            let server = MCPServer(runner: runner, isEnabled: enabled)
            let response = await server.handle(
                JSONRPCRequest(id: .int(11), method: "server/discover", params: stateless()))
            results.append(try #require(response?.result))
        }

        let result = results[0]
        #expect(results.allSatisfy { $0 == result })
        #expect(result["resultType"]?.stringValue == "complete")
        #expect(
            result["supportedVersions"]?.arrayValue?.compactMap(\.stringValue)
                == Self.supported)
        #expect(result["capabilities"] == .object(["tools": .object([:])]))
        let serverInfo = result["_meta"]?["io.modelcontextprotocol/serverInfo"]
        #expect(serverInfo?["name"]?.stringValue == "gancho")
        #expect(serverInfo?["version"]?.stringValue == MCPServer.defaultServerVersion)
        #expect(result["ttlMs"]?.intValue == 0)
        #expect(result["cacheScope"]?.stringValue == "private")
        let text = try #require(
            String(bytes: try JSONEncoder().encode(result), encoding: .utf8))
        #expect(!text.contains("Secret"))
    }

    @Test("stateless tools/list and tools/call work without initialize")
    func statelessTools() async throws {
        let server = try await server(enabled: true)
        let listed = await server.handle(
            JSONRPCRequest(id: .int(15), method: "tools/list", params: stateless()))
        #expect(listed?.result?["tools"]?.arrayValue?.count == 5)
        #expect(listed?.result?["resultType"]?.stringValue == "complete")
        #expect(listed?.result?["ttlMs"]?.intValue == 0)
        #expect(listed?.result?["cacheScope"]?.stringValue == "private")
        let serverInfoKey = "io.modelcontextprotocol/serverInfo"
        #expect(
            listed?.result?["_meta"]?[serverInfoKey]?["version"]?.stringValue
                == MCPServer.defaultServerVersion)

        let call = stateless([
            "name": .string("search_clips"),
            "arguments": .object(["query": .string("alpha")])
        ])
        for enabled in [true, false] {
            let server = try await self.server(enabled: enabled)
            let response = await server.handle(
                JSONRPCRequest(id: .int(18), method: "tools/call", params: call))
            #expect(response?.result?["resultType"]?.stringValue == "complete")
            #expect(response?.result?["isError"]?.boolValue == !enabled)
            #expect(response?.result?["_meta"]?[serverInfoKey]?["name"]?.stringValue == "gancho")
        }
    }

    @Test("an unknown protocol version returns -32022 with a bounded echo")
    func unsupportedProtocolVersion() async throws {
        let server = try await server(enabled: true)
        for method in ["server/discover", "tools/list", "tools/call"] {
            let response = await server.handle(
                JSONRPCRequest(
                    id: .int(20), method: method,
                    params: stateless(version: .string("2099-01-01"))))
            #expect(response?.error?.code == -32022)
            #expect(
                response?.error?.data?["supported"]?.arrayValue?.compactMap(\.stringValue)
                    == Self.supported)
            #expect(response?.error?.data?["requested"]?.stringValue == "2099-01-01")
        }

        let hostile = "2099\u{001B}[31m\n\r\0a" + String(repeating: "\u{0301}", count: 200)
        let response = await server.handle(
            JSONRPCRequest(
                id: .int(21), method: "tools/list",
                params: stateless(version: .string(hostile))))
        let echoed = try #require(response?.error?.data?["requested"]?.stringValue)
        #expect(echoed.utf8.count <= 64)
        #expect(echoed.utf8.starts(with: "2099[31ma\u{0301}".utf8))
    }

    @Test("stateless requests with malformed metadata are rejected")
    func malformedStatelessMetadata() async throws {
        let server = try await server(enabled: true)
        let requests: [(String, JSONValue?)] = [
            ("server/discover", nil),
            ("server/discover", stateless(version: nil)),
            ("server/discover", stateless(capabilities: nil)),
            ("tools/list", stateless(capabilities: nil)),
            ("tools/list", stateless(capabilities: .string("none"))),
            ("tools/list", stateless(version: .int(2026))),
            ("tools/list", stateless(version: nil)),
            (
                "ping",
                .object(["_meta": .object(["io.modelcontextprotocol/clientInfo": .object([:])])])
            )
        ]
        for (method, params) in requests {
            let response = await server.handle(
                JSONRPCRequest(id: .int(30), method: method, params: params))
            #expect(response?.error?.code == -32602, "\(method) \(String(describing: params))")
        }
    }

    @Test("_meta without stateless keys stays handshake-era")
    func unrelatedMetadata() async throws {
        let server = try await server(enabled: true)
        let response = await server.handle(
            JSONRPCRequest(
                id: .int(33), method: "tools/list",
                params: .object(["_meta": .object(["progressToken": .int(1)])])))
        #expect(response?.result?["tools"]?.arrayValue?.count == 5)
        #expect(response?.result?["resultType"] == nil)
    }

    @Test("unknown methods and tools are protocol errors with a bounded echo")
    func boundedUnknownNames() async throws {
        let server = try await server(enabled: true)
        let name = "nope\u{001B}" + String(repeating: "x", count: 500)
        let method = await server.handle(
            JSONRPCRequest(id: .int(34), method: name, params: nil))
        #expect(method?.error?.code == -32601)
        let tool = await server.handle(
            JSONRPCRequest(
                id: .int(35), method: "tools/call", params: .object(["name": .string(name)])))
        #expect(tool?.error?.code == -32602)
        for message in [method?.error?.message, tool?.error?.message] {
            let message = try #require(message)
            #expect(message.contains("nopex"))
            #expect(message.utf8.count <= 100)
        }
    }

    @Test("ping exists only for handshake-era clients")
    func pingByEra() async throws {
        let server = try await server(enabled: true)
        let legacy = await server.handle(
            JSONRPCRequest(id: .int(31), method: "ping", params: nil))
        #expect(legacy?.result == .object([:]))
        let modern = await server.handle(
            JSONRPCRequest(id: .int(32), method: "ping", params: stateless()))
        #expect(modern?.error?.code == -32601)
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
        let result = try #require(response?.result)
        let tools = result["tools"]?.arrayValue
        #expect(tools?.count == 5)
        let names = (tools ?? []).compactMap { $0["name"]?.stringValue }
        #expect(names.contains("list_boards"))
        #expect(result["resultType"] == nil)
        #expect(result["ttlMs"] == nil)
        #expect(result["cacheScope"] == nil)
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

    @Test("only LF delimits a message, a trailing CR is dropped and long lines are refused")
    func stdioLineDelimiting() async throws {
        var transport = MCPStdioTransport(server: try await server(enabled: true))
        transport.maximumLineBytes = 200
        let inPipe = Pipe()
        let outPipe = Pipe()
        let wireInput = [
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\",\"params\":"
                + "{\"q\":\"a\u{2028}b\u{0085}c\u{2029}d\"}}",
            #"{"jsonrpc":"2.0","id":2,"method":"ping"}"# + "\r",
            "\r",
            String(repeating: "x", count: 500),
            // No trailing newline: the last message still gets its answer.
            #"{"jsonrpc":"2.0","id":3,"method":"ping"}"#
        ].joined(separator: "\n")

        try inPipe.fileHandleForWriting.write(contentsOf: Data(wireInput.utf8))
        try inPipe.fileHandleForWriting.close()
        await transport.run(
            input: inPipe.fileHandleForReading, output: outPipe.fileHandleForWriting)
        try outPipe.fileHandleForWriting.close()

        let output = try outPipe.fileHandleForReading.readToEnd() ?? Data()
        let replies = try output.split(separator: 0x0A).map {
            try JSONDecoder().decode(JSONValue.self, from: Data($0))
        }
        #expect(replies.map { $0["id"] } == [.int(1), .int(2), .null, .int(3)])
        #expect(replies.map { $0["error"]?["code"]?.intValue } == [nil, nil, -32600, nil])
    }
}
