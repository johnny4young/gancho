import Foundation
import GanchoKit

/// JSON-RPC 2.0 dispatcher implementing the slice of MCP a clipboard server
/// needs: `initialize`, `server/discover`, `tools/list`, `tools/call`, and
/// `ping`. Transport is someone else's job — feed it decoded requests, get
/// responses (or `nil` for notifications) back. That keeps the whole protocol
/// layer unit-testable without a pipe.
///
/// When the feature is OFF (`isEnabled == false`) the server still completes
/// the handshake so a client can connect, but advertises zero tools and
/// refuses every `tools/call` — opt-in, enforced at the protocol edge.
public struct MCPServer: Sendable {
    /// Kept in sync with `project.yml` `MARKETING_VERSION` (verified by
    /// `ReleaseMetadataTests` and `scripts/check-version-sync.sh`) so SwiftPM
    /// builds report the release version without an embedded Info.plist.
    public static let defaultServerVersion = "0.16.0"
    public static let latestProtocolVersion = "2026-07-28"
    /// Fallback MCP revision when the client doesn't state one; we echo the
    /// client's requested version when it does, for maximum compatibility.
    public static let defaultProtocolVersion = "2025-06-18"
    public static let supportedProtocolVersions = [latestProtocolVersion, defaultProtocolVersion]

    private static let metaKey = "_meta"
    private static let protocolVersionMetaKey = "io.modelcontextprotocol/protocolVersion"
    private static let serverInfoMetaKey = "io.modelcontextprotocol/serverInfo"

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
        let requestedVersion = requestedMetaProtocolVersion(in: request.params)

        if request.method != "initialize",
            let requestedVersion,
            !Self.supportedProtocolVersions.contains(requestedVersion)
        {
            return JSONRPCResponse(
                id: id,
                error: .unsupportedProtocolVersion(
                    requested: requestedVersion,
                    supported: Self.supportedProtocolVersions))
        }

        switch request.method {
        case "initialize":
            return JSONRPCResponse(
                id: id, result: await initializeResult(params: request.params))
        case "server/discover":
            return JSONRPCResponse(id: id, result: await discoverResult())
        case "ping":
            return JSONRPCResponse(id: id, result: .object([:]))
        case "tools/list":
            return JSONRPCResponse(
                id: id, result: await toolsListResult(protocolVersion: requestedVersion))
        case "tools/call":
            return await toolsCallResult(
                id: id, params: request.params, protocolVersion: requestedVersion)
        default:
            return JSONRPCResponse(id: id, error: .methodNotFound(request.method))
        }
    }

    // MARK: - Methods

    private func requestedMetaProtocolVersion(in params: JSONValue?) -> String? {
        params?[Self.metaKey]?[Self.protocolVersionMetaKey]?.stringValue
    }

    private func serverInstructions() async -> String {
        if !isEnabled {
            return "Gancho MCP access is currently off. Enable it in Gancho Settings."
        }
        return switch await runner.grantResolution() {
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

    private func initializeResult(params: JSONValue?) async -> JSONValue {
        let version = params?["protocolVersion"]?.stringValue ?? Self.defaultProtocolVersion
        let instructions = await serverInstructions()
        return .object([
            "protocolVersion": .string(version),
            "capabilities": .object(["tools": .object([:])]),
            "serverInfo": .object([
                "name": .string("gancho"),
                "version": .string(serverVersion)
            ]),
            "instructions": .string(instructions)
        ])
    }

    private func discoverResult() async -> JSONValue {
        let instructions = await serverInstructions()
        return .object([
            "resultType": .string("complete"),
            "supportedVersions": .array(Self.supportedProtocolVersions.map(JSONValue.string)),
            "capabilities": .object(["tools": .object([:])]),
            Self.metaKey: .object([
                Self.serverInfoMetaKey: .object([
                    "name": .string("gancho"),
                    "version": .string(serverVersion)
                ])
            ]),
            "instructions": .string(instructions),
            "ttlMs": .int(0),
            "cacheScope": .string("private")
        ])
    }

    private func toolsListResult(protocolVersion: String?) async -> JSONValue {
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
        var object: [String: JSONValue] = [
            "tools": (try? JSONValue(encoding: tools)) ?? .array([])
        ]
        if protocolVersion == Self.latestProtocolVersion {
            // Live grant state can revoke or disable tools at any time; never cache.
            object["resultType"] = .string("complete")
            object["ttlMs"] = .int(0)
            object["cacheScope"] = .string("private")
        }
        return .object(object)
    }

    private func toolsCallResult(
        id: JSONValue, params: JSONValue?, protocolVersion: String?
    ) async -> JSONRPCResponse {
        guard let name = params?["name"]?.stringValue else {
            return JSONRPCResponse(id: id, error: .invalidParams("missing tool name"))
        }
        guard isEnabled else {
            let denied = MCPToolResult(
                text: "Gancho MCP access is OFF. Enable it in Gancho → Settings.", isError: true)
            return JSONRPCResponse(
                id: id, result: withResultType(encode(denied), for: protocolVersion))
        }
        let arguments = params?["arguments"] ?? .object([:])
        let result = await runner.call(tool: name, arguments: arguments)
        return JSONRPCResponse(
            id: id, result: withResultType(encode(result), for: protocolVersion))
    }

    private func withResultType(_ result: JSONValue, for protocolVersion: String?) -> JSONValue {
        guard protocolVersion == Self.latestProtocolVersion,
            case .object(var object) = result
        else { return result }
        object["resultType"] = .string("complete")
        return .object(object)
    }

    private func encode(_ result: MCPToolResult) -> JSONValue {
        (try? JSONValue(encoding: result))
            ?? .object(["content": .array([]), "isError": .bool(true)])
    }
}
