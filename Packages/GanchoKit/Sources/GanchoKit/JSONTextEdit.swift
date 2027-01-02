import Foundation

/// Sets one value in the text of a JSON object and leaves every other byte as
/// it was. `JSONSerialization` would reorder the keys and turn 0.7 into
/// 0.69999999999999996. The caller has already parsed the text.
enum JSONTextEdit {
    private struct Member {
        let key: String
        let start: Int
        let value: Range<Int>
    }

    static func render(_ value: Any) throws -> String {
        let data = try JSONSerialization.data(
            withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// Every key of `path` but the last must lead to an object, or be missing.
    static func setting(_ value: Any, at path: [String], in json: Data) throws -> Data {
        var text = [UInt8](json)
        guard var open = text.firstIndex(of: UInt8(ascii: "{"))
        else { throw MCPClientConfigError.unexpectedFormat }
        for (depth, key) in path.enumerated() {
            let members = try members(of: open, in: text)
            let matches = members.filter { $0.key == key }
            // Parsers disagree on which of two equal keys counts.
            guard matches.count < 2 else { throw MCPClientConfigError.unexpectedFormat }
            let rest = path[(depth + 1)...]
            if let match = matches.first {
                if rest.isEmpty {
                    let new = try indented(value, like: text[..<match.start])
                    text.replaceSubrange(match.value, with: new.utf8)
                    return Data(text)
                }
                open = match.value.lowerBound
                continue
            }
            let nested = rest.reversed().reduce(value) { [$1: $0] }
            if let last = members.last {
                let space = tail(of: text[..<last.start], while: isWhitespace)
                let new = try indented(nested, like: text[..<last.start])
                text.insert(
                    contentsOf: Array(",".utf8) + space + Array("\"\(key)\" : \(new)".utf8),
                    at: last.value.upperBound)
            } else {
                let close = text[open...].firstIndex(of: UInt8(ascii: "}")) ?? open
                let new = try indented([key: nested], like: text[..<open])
                text.replaceSubrange(open...close, with: new.utf8)
            }
            return Data(text)
        }
        return json
    }

    /// The value's later lines start at the indentation of the line it goes on.
    private static func indented(_ value: Any, like before: ArraySlice<UInt8>) throws -> String {
        let line = tail(of: before) { $0 != UInt8(ascii: "\n") }
        let indent = String(bytes: line.prefix(while: isWhitespace), encoding: .utf8) ?? ""
        return try render(value).replacingOccurrences(of: "\n", with: "\n\(indent)")
    }

    private static func tail(
        of bytes: ArraySlice<UInt8>, while matches: (UInt8) -> Bool
    ) -> ArraySlice<UInt8> {
        bytes[(bytes.lastIndex { !matches($0) }.map { $0 + 1 } ?? bytes.startIndex)...]
    }

    private static func isWhitespace(_ byte: UInt8) -> Bool {
        [0x20, 0x09, 0x0A, 0x0D].contains(byte)
    }

    private static func members(of open: Int, in text: [UInt8]) throws -> [Member] {
        var members: [Member] = []
        var key: Range<Int>?
        var valueStart: Int?
        var end = open
        var depth = 0
        var index = open + 1
        func close() throws {
            guard let name = key, let start = valueStart else { return }
            guard let decoded = try? JSONDecoder().decode(String.self, from: Data(text[name]))
            else { throw MCPClientConfigError.unexpectedFormat }
            members.append(Member(key: decoded, start: name.lowerBound, value: start..<end))
            key = nil
            valueStart = nil
        }
        while index < text.count {
            let start = index
            index += 1
            switch text[start] {
            case let byte where isWhitespace(byte): continue
            case UInt8(ascii: ",") where depth == 0:
                try close()
                continue
            case UInt8(ascii: ":") where depth == 0: continue
            case UInt8(ascii: "\""):
                while index < text.count, text[index] != UInt8(ascii: "\"") {
                    index += text[index] == UInt8(ascii: "\\") ? 2 : 1
                }
                index += 1
            case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                if depth == 0 {
                    try close()
                    return members
                }
                depth -= 1
            default: break
            }
            end = index
            if key == nil { key = start..<index } else if valueStart == nil { valueStart = start }
        }
        throw MCPClientConfigError.unexpectedFormat
    }
}
