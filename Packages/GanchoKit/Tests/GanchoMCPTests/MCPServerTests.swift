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
        #expect(
            response?.result?["serverInfo"]?["version"]?.stringValue
                == MCPServer.defaultServerVersion)
        #expect(response?.result?["serverInfo"]?["version"]?.stringValue != "0.1.0")
    }

    @Test("initialize without protocolVersion falls back to legacy default")
    func initializeDefaultsToLegacyVersion() async throws {
        let server = try await server(enabled: true)
        let response = await server.handle(
            JSONRPCRequest(id: .int(10), method: "initialize", params: nil))
        #expect(response?.result?["protocolVersion"]?.stringValue == "2025-06-18")
        #expect(
            response?.result?["serverInfo"]?["version"]?.stringValue
                == MCPServer.defaultServerVersion)
    }

    @Test("server/discover returns stateless metadata without caching live grant state")
    func serverDiscover() async throws {
        let server = try await server(enabled: true)
        let response = await server.handle(
            JSONRPCRequest(id: .int(11), method: "server/discover", params: nil))
        #expect(response?.error == nil)
        let result = try #require(response?.result)
        #expect(result["resultType"]?.stringValue == "complete")
        #expect(
            result["supportedVersions"]?.arrayValue?.compactMap(\.stringValue)
                == ["2026-07-28", "2025-06-18"])
        #expect(result["capabilities"]?["tools"] == .object([:]))
        let serverInfo = result["_meta"]?["io.modelcontextprotocol/serverInfo"]
        #expect(serverInfo?["name"]?.stringValue == "gancho")
        #expect(serverInfo?["version"]?.stringValue == MCPServer.defaultServerVersion)
        #expect(result["instructions"]?.stringValue?.isEmpty == false)
        #expect(result["ttlMs"]?.intValue == 0)
        #expect(result["cacheScope"]?.stringValue == "private")
    }

    @Test("server/discover reports disabled and revoked state without leaking tools")
    func serverDiscoverDisabledAndRevoked() async throws {
        let disabledServer = try await server(enabled: false)
        let disabledResponse = await disabledServer.handle(
            JSONRPCRequest(id: .int(12), method: "server/discover", params: nil))
        let disabledResult = try #require(disabledResponse?.result)
        #expect(
            disabledResult["instructions"]?.stringValue?.contains("currently off") == true)
        #expect(
            disabledResult["_meta"]?["io.modelcontextprotocol/serverInfo"]?["version"]?.stringValue
                == MCPServer.defaultServerVersion)
        #expect(disabledResult["ttlMs"]?.intValue == 0)
        #expect(disabledResult["cacheScope"]?.stringValue == "private")
        let disabledTools = await disabledServer.handle(
            JSONRPCRequest(id: .int(13), method: "tools/list", params: nil))
        #expect(disabledTools?.result?["tools"]?.arrayValue?.isEmpty == true)

        let store = try MCPTestStore.make()
        let grant = MCPClientGrant(
            clientName: "Revoked",
            contextPack: MCPContextPack(name: "Favorites", boardID: Pinboard.favoritesID),
            revokedAt: .now)
        let revokedRunner = MCPToolRunner(store: store, grantProvider: { .revoked(grant) })
        let revokedServer = MCPServer(runner: revokedRunner, isEnabled: true)
        let revokedResponse = await revokedServer.handle(
            JSONRPCRequest(id: .int(14), method: "server/discover", params: nil))
        let revokedResult = try #require(revokedResponse?.result)
        #expect(revokedResult["instructions"]?.stringValue?.contains("revoked") == true)
        #expect(revokedResult["ttlMs"]?.intValue == 0)
        #expect(revokedResult["cacheScope"]?.stringValue == "private")
    }

    @Test("stateless 2026-07-28 tools/list works without initialize and respects grants")
    func statelessToolsList() async throws {
        let params: JSONValue = .object([
            "_meta": .object([
                "io.modelcontextprotocol/protocolVersion": .string("2026-07-28")
            ])
        ])
        let enabledServer = try await server(enabled: true)
        let response = await enabledServer.handle(
            JSONRPCRequest(id: .int(15), method: "tools/list", params: params))
        let result = try #require(response?.result)
        #expect(result["resultType"]?.stringValue == "complete")
        #expect(result["ttlMs"]?.intValue == 0)
        #expect(result["cacheScope"]?.stringValue == "private")
        #expect(result["tools"]?.arrayValue?.count == 5)

        let store = try MCPTestStore.make()
        let readOnlyGrant = MCPClientGrant(
            clientName: "Read only",
            scope: .all,
            accessMode: .readOnly,
            contextPack: MCPContextPack(name: "Favorites", boardID: Pinboard.favoritesID))
        let readOnlyServer = MCPServer(
            runner: MCPToolRunner(store: store, grantProvider: { .active(readOnlyGrant) }),
            isEnabled: true)
        let roResponse = await readOnlyServer.handle(
            JSONRPCRequest(id: .int(16), method: "tools/list", params: params))
        let roNames = (roResponse?.result?["tools"]?.arrayValue ?? [])
            .compactMap { $0["name"]?.stringValue }
        #expect(roNames.count == 4)
        #expect(!roNames.contains("create_pin"))

        let revokedGrant = MCPClientGrant(
            clientName: "Revoked",
            contextPack: MCPContextPack(name: "Favorites", boardID: Pinboard.favoritesID),
            revokedAt: .now)
        let revokedServer = MCPServer(
            runner: MCPToolRunner(store: store, grantProvider: { .revoked(revokedGrant) }),
            isEnabled: true)
        let revResponse = await revokedServer.handle(
            JSONRPCRequest(id: .int(17), method: "tools/list", params: params))
        #expect(revResponse?.result?["tools"]?.arrayValue?.isEmpty == true)
        #expect(revResponse?.result?["resultType"]?.stringValue == "complete")
        #expect(revResponse?.result?["ttlMs"]?.intValue == 0)
        #expect(revResponse?.result?["cacheScope"]?.stringValue == "private")
    }

    @Test("stateless 2026-07-28 tools/call runs without initialize and respects opt-in gate")
    func statelessToolsCall() async throws {
        let params: JSONValue = .object([
            "name": .string("search_clips"),
            "arguments": .object(["query": .string("alpha")]),
            "_meta": .object([
                "io.modelcontextprotocol/protocolVersion": .string("2026-07-28")
            ])
        ])
        let enabledServer = try await server(enabled: true)
        let response = await enabledServer.handle(
            JSONRPCRequest(id: .int(18), method: "tools/call", params: params))
        #expect(response?.result?["resultType"]?.stringValue == "complete")
        #expect(response?.result?["isError"]?.boolValue == false)
        let text = response?.result?["content"]?.arrayValue?.first?["text"]?.stringValue ?? "{}"
        let parsed = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        #expect(parsed["count"]?.intValue == 2)

        let disabledServer = try await server(enabled: false)
        let disabledResponse = await disabledServer.handle(
            JSONRPCRequest(id: .int(19), method: "tools/call", params: params))
        #expect(disabledResponse?.result?["resultType"]?.stringValue == "complete")
        #expect(disabledResponse?.result?["isError"]?.boolValue == true)
    }

    @Test("unsupported _meta protocolVersion returns -32022 and bounds huge values")
    func unsupportedProtocolVersion() async throws {
        let server = try await server(enabled: true)
        for method in ["server/discover", "ping", "tools/list", "tools/call"] {
            let response = await server.handle(
                JSONRPCRequest(
                    id: .int(20), method: method,
                    params: .object([
                        "_meta": .object([
                            "io.modelcontextprotocol/protocolVersion": .string("2099-01-01")
                        ])
                    ])))
            #expect(response?.error?.code == -32022)
            #expect(
                response?.error?.data?["supported"]?.arrayValue?.compactMap(\.stringValue)
                    == ["2026-07-28", "2025-06-18"])
            #expect(response?.error?.data?["requested"]?.stringValue == "2099-01-01")
        }

        let hugeVersion = String(repeating: "x", count: 500)
        let hugeResponse = await server.handle(
            JSONRPCRequest(
                id: .int(21), method: "ping",
                params: .object([
                    "_meta": .object([
                        "io.modelcontextprotocol/protocolVersion": .string(hugeVersion)
                    ])
                ])))
        #expect(hugeResponse?.error?.code == -32022)
        let echoed = try #require(hugeResponse?.error?.data?["requested"]?.stringValue)
        #expect(echoed.utf8.count <= 64)

        let combiningAndControl =
            "2099\u{001B}[31m\n\r\0" + "a" + String(repeating: "\u{0301}", count: 200)
        let sanitizedResponse = await server.handle(
            JSONRPCRequest(
                id: .int(22), method: "ping",
                params: .object([
                    "_meta": .object([
                        "io.modelcontextprotocol/protocolVersion": .string(combiningAndControl)
                    ])
                ])))
        #expect(sanitizedResponse?.error?.code == -32022)
        let sanitized = try #require(sanitizedResponse?.error?.data?["requested"]?.stringValue)
        #expect(sanitized.utf8.count <= 64)
        #expect(
            !sanitized.unicodeScalars.contains {
                CharacterSet.controlCharacters.contains($0)
            })
        #expect(sanitized.utf8.starts(with: "2099[31ma\u{0301}".utf8))
    }

    @Test("malformed _meta protocolVersion types fall back without crashing")
    func malformedMetaProtocolVersion() async throws {
        let server = try await server(enabled: true)
        let badMetas: [JSONValue] = [
            .string("not-an-object"),
            .object(["io.modelcontextprotocol/protocolVersion": .int(2026)]),
            .object(["io.modelcontextprotocol/protocolVersion": .array([.string("2026-07-28")])]),
            .object(["io.modelcontextprotocol/protocolVersion": .null]),
            .object(["io.modelcontextprotocol/protocolVersion": .bool(true)])
        ]
        for (index, meta) in badMetas.enumerated() {
            let response = await server.handle(
                JSONRPCRequest(
                    id: .int(30 + index), method: "tools/list",
                    params: .object(["_meta": meta])))
            #expect(response?.error == nil)
            #expect(response?.result?["resultType"] == nil)
            #expect(response?.result?["tools"]?.arrayValue?.count == 5)
        }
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
}
