import Foundation
import GanchoKit

/// JSON-RPC 2.0 dispatcher implementing the slice of MCP a clipboard server
/// needs: `initialize`, `server/discover`, `tools/list`, `tools/call`, and
/// `ping`. Transport is someone else's job — feed it decoded requests, get responses (or `nil` for
/// notifications) back. That keeps the whole protocol layer unit-testable
/// without a pipe.
///
/// When the feature is OFF (`isEnabled == false`) the server still completes
/// the handshake so a client can connect, but advertises zero tools and
/// refuses every `tools/call` — opt-in, enforced at the protocol edge.
public struct MCPServer: Sendable {
    /// Must match `project.yml` `MARKETING_VERSION` (`make release-check` fails
    /// on drift): SwiftPM builds of the CLI carry no Info.plist to read it from.
    public static let defaultServerVersion = "0.16.0"
    /// The stateless revision: every request states it in `_meta`.
    public static let latestProtocolVersion = "2026-07-28"
    /// Revisions `initialize` answers verbatim, newest first. 2025-03-26 is not
    /// one: it requires JSON-RPC batches, which the transport refuses.
    private static let handshakeProtocolVersions = ["2025-11-25", "2025-06-18", "2024-11-05"]
    public static let supportedProtocolVersions =
        [latestProtocolVersion] + handshakeProtocolVersions

    private static let protocolVersionMetaKey = "io.modelcontextprotocol/protocolVersion"
    private static let capabilitiesMetaKey = "io.modelcontextprotocol/clientCapabilities"
    private static let serverInfoMetaKey = "io.modelcontextprotocol/serverInfo"
    /// Any of these in `_meta` marks a stateless request, which then owes a version.
    private static let statelessMetaKeys = [
        capabilitiesMetaKey, "io.modelcontextprotocol/clientInfo",
        "io.modelcontextprotocol/logLevel"
    ]

    private let runner: MCPToolRunner
    private let isEnabled: Bool
    private let serverVersion: String

    public init(
        runner: MCPToolRunner,
        isEnabled: Bool,
        serverVersion: String = Self.defaultServerVersion
    ) {
        self.runner = runner
        self.isEnabled = isEnabled
        self.serverVersion = serverVersion
    }

    /// Handles one request. Returns `nil` for notifications (no reply per
    /// JSON-RPC 2.0).
    public func handle(_ request: JSONRPCRequest) async -> JSONRPCResponse? {
        if request.isNotification { return nil }
        let id = request.id ?? .null
        let stateless: Bool
        do {
            stateless = try isStateless(request)
        } catch {
            return JSONRPCResponse(id: id, error: error)
        }

        switch request.method {
        case "initialize":
            return JSONRPCResponse(
                id: id, result: await initializeResult(params: request.params))
        case "server/discover":
            return JSONRPCResponse(id: id, result: discoverResult())
        // The stateless revision removed `ping`.
        case "ping" where !stateless:
            return JSONRPCResponse(id: id, result: .object([:]))
        case "tools/list":
            return JSONRPCResponse(id: id, result: await toolsListResult(stateless: stateless))
        case "tools/call":
            return await toolsCallResult(id: id, params: request.params, stateless: stateless)
        default:
            return JSONRPCResponse(id: id, error: .methodNotFound(request.method))
        }
    }

    // MARK: - Methods

    /// Whether the request follows the stateless revision, rejecting metadata
    /// that revision calls malformed and versions the server does not speak.
    private func isStateless(_ request: JSONRPCRequest) throws(JSONRPCError) -> Bool {
        // `initialize` selects handshake semantics whatever `_meta` says.
        if request.method == "initialize" { return false }
        let meta = request.params?["_meta"]
        switch meta?[Self.protocolVersionMetaKey] {
        case .string(let version):
            guard Self.supportedProtocolVersions.contains(version) else {
                throw .unsupportedProtocolVersion(
                    requested: version, supported: Self.supportedProtocolVersions)
            }
            guard version == Self.latestProtocolVersion else { return false }
            guard case .object = meta?[Self.capabilitiesMetaKey] else {
                throw .invalidParams("missing client capabilities")
            }
            return true
        // Handshake-era requests carry no such keys; `server/discover` needs them.
        case nil
        where request.method != "server/discover"
            && Self.statelessMetaKeys.allSatisfy({ meta?[$0] == nil }):
            return false
        default:
            throw .invalidParams("missing or invalid protocol version")
        }
    }

    private func initializeResult(params: JSONValue?) async -> JSONValue {
        let version: String
        switch params?["protocolVersion"]?.stringValue {
        case let requested? where Self.handshakeProtocolVersions.contains(requested):
            version = requested
        // Its clients also speak 2024-11-05; the older ones know nothing newer.
        case "2025-03-26": version = "2024-11-05"
        default: version = Self.handshakeProtocolVersions[0]
        }
        let resolution = await runner.grantResolution()
        let instructions: String
        if !isEnabled {
            instructions = "Gancho MCP access is currently off. Enable it in Gancho Settings."
        } else {
            instructions =
                switch resolution {
                case .active(let grant):
                    "Gancho client \(grant.safeClientName) is approved with \(grant.scope.rawValue) scope and \(grant.accessMode.rawValue) access."
                case .disabled:
                    "Gancho MCP access is currently off. Enable it in Gancho Settings."
                case .missing:
                    "This MCP process has no approved client grant. Create one in Gancho Settings."
                case .invalidContext:
                    "This MCP client grant has no explicit context. Create a new grant in Gancho Settings."
                case .expired:
                    "This MCP client grant expired. Renew it in Gancho Settings."
                case .revoked:
                    "This MCP client grant was revoked. Create a new grant in Gancho Settings."
                }
        }
        return .object([
            "protocolVersion": .string(version),
            "capabilities": .object(["tools": .object([:])]),
            "serverInfo": serverInfo,
            "instructions": .string(instructions)
        ])
    }

    private var serverInfo: JSONValue {
        .object(["name": .string("gancho"), "version": .string(serverVersion)])
    }

    /// What the stateless revision expects on every result.
    private var completeResult: [String: JSONValue] {
        [
            "resultType": .string("complete"),
            "_meta": .object([Self.serverInfoMetaKey: serverInfo])
        ]
    }

    /// Listing and discovery results also carry cache hints. Never cache: grants
    /// change at any time, and an update changes the version.
    private var uncachedResult: [String: JSONValue] {
        completeResult.merging(["ttlMs": .int(0), "cacheScope": .string("private")]) { _, new in
            new
        }
    }

    /// Reads neither the enabled switch, the grant nor the store, so every
    /// caller gets the same answer before any access is checked.
    private func discoverResult() -> JSONValue {
        adding(
            uncachedResult,
            to: .object([
                "supportedVersions": .array(Self.supportedProtocolVersions.map(JSONValue.string)),
                "capabilities": .object(["tools": .object([:])]),
                "instructions": .string(
                    "Gancho lists tools only while MCP access is on and this client has a "
                        + "live grant. Manage both in Gancho Settings.")
            ]))
    }

    private func toolsListResult(stateless: Bool) async -> JSONValue {
        let resolution = await runner.grantResolution()
        let tools: [MCPToolDescriptor]
        if isEnabled, case .active(let grant) = resolution {
            tools = MCPToolRunner.toolDescriptors.filter { descriptor in
                grant.accessMode.allowsWrites
                    || descriptor.name != MCPToolName.createPin.rawValue
            }
        } else {
            tools = []
        }
        let listed =
            (try? JSONValue(encoding: ToolsList(tools: tools))) ?? .object(["tools": .array([])])
        return stateless ? adding(uncachedResult, to: listed) : listed
    }

    private func toolsCallResult(
        id: JSONValue, params: JSONValue?, stateless: Bool
    ) async -> JSONRPCResponse {
        guard let name = params?["name"]?.stringValue else {
            return JSONRPCResponse(id: id, error: .invalidParams("missing tool name"))
        }
        guard MCPToolName(rawValue: name) != nil else {
            return JSONRPCResponse(
                id: id, error: .invalidParams("unknown tool \(JSONRPCError.echoed(name))"))
        }
        guard isEnabled else {
            let denied = MCPToolResult(
                text: "Gancho MCP access is OFF. Enable it in Gancho → Settings.", isError: true)
            return JSONRPCResponse(id: id, result: encode(denied, stateless: stateless))
        }
        let arguments = params?["arguments"] ?? .object([:])
        let result = await runner.call(tool: name, arguments: arguments)
        return JSONRPCResponse(id: id, result: encode(result, stateless: stateless))
    }

    private func encode(_ result: MCPToolResult, stateless: Bool) -> JSONValue {
        let encoded =
            (try? JSONValue(encoding: result))
            ?? .object(["content": .array([]), "isError": .bool(true)])
        return stateless ? adding(completeResult, to: encoded) : encoded
    }

    private func adding(_ fields: [String: JSONValue], to result: JSONValue) -> JSONValue {
        guard case .object(let members) = result else { return result }
        return .object(members.merging(fields) { _, new in new })
    }

    private struct ToolsList: Encodable {
        let tools: [MCPToolDescriptor]
    }
}
