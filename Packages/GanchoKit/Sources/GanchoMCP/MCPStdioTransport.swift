import Foundation

/// Newline-delimited JSON-RPC over stdio — the transport MCP clients (Claude
/// Desktop, Cursor) spawn and talk to. One JSON message per line; responses
/// go to stdout, diagnostics must stay on stderr so they never corrupt the
/// stream. The protocol logic lives in `MCPServer`; this only moves bytes.
public struct MCPStdioTransport: Sendable {
    private let server: MCPServer

    public init(server: MCPServer) {
        self.server = server
    }

    /// Pumps requests until stdin reaches EOF (the client disconnected).
    public func run(
        input: FileHandle = .standardInput, output: FileHandle = .standardOutput
    ) async {
        do {
            for try await line in input.bytes.lines {
                guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                if let response = await response(forLine: line) {
                    write(response, to: output)
                }
            }
        } catch {
            // A read error ends the session like EOF; nothing to recover.
        }
    }

    /// Decodes one line and dispatches it. Text that is not JSON yields a parse
    /// error with a null id; JSON that is not a request yields an invalid-request
    /// error that echoes its id, so the client can match the reply.
    func response(forLine line: String) async -> JSONRPCResponse? {
        let data = Data(line.utf8)
        if let request = try? JSONDecoder().decode(JSONRPCRequest.self, from: data),
            Self.hasValidID(request.id)
        {
            return await server.handle(request)
        }
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return JSONRPCResponse(id: .null, error: .parseFailure)
        }
        return JSONRPCResponse(id: Self.echoableID(from: value), error: .invalidRequest)
    }

    /// JSON-RPC 2.0 allows omitted `id` (notification) or string, number, or null.
    private static func hasValidID(_ id: JSONValue?) -> Bool {
        switch id {
        case nil, .null, .string, .int, .double: true
        case .bool, .array, .object: false
        }
    }

    /// JSON-RPC 2.0 restricts `id` to string, number, or null; non-scalar or
    /// boolean ids on an invalid request must reply with `null`.
    private static func echoableID(from value: JSONValue) -> JSONValue {
        switch value["id"] {
        case .string(let id): .string(id)
        case .int(let id): .int(id)
        case .double(let id): .double(id)
        default: .null
        }
    }

    private func write(_ response: JSONRPCResponse, to output: FileHandle) {
        // Compact (no pretty-printing): the message MUST be a single line.
        guard var data = try? JSONEncoder().encode(response) else { return }
        data.append(0x0A)  // \n delimiter
        try? output.write(contentsOf: data)
    }
}
