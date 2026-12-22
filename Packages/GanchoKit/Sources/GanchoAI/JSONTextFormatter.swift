import Foundation

/// Reformats JSON text without recursion or re-serialization: keys, strings and numbers are
/// copied byte for byte. Callers validate with `JSONSerialization` first.
enum JSONTextFormatter {
    private static let quote = UInt8(ascii: "\"")
    private static let backslash = UInt8(ascii: "\\")
    private static let openBrace = UInt8(ascii: "{")
    private static let closeBrace = UInt8(ascii: "}")
    private static let openBracket = UInt8(ascii: "[")
    private static let closeBracket = UInt8(ascii: "]")
    private static let colon = UInt8(ascii: ":")
    private static let comma = UInt8(ascii: ",")
    private static let space = UInt8(ascii: " ")
    private static let newline = UInt8(ascii: "\n")
    private static let whitespace: Set<UInt8> = [space, newline, 0x09, 0x0D]
    /// The parser accepts one leading BOM, so it is not part of the document.
    private static let utf8BOM: [UInt8] = [0xEF, 0xBB, 0xBF]

    static func minify(_ text: String) -> String {
        var bytes = text.utf8[...]
        if bytes.starts(with: utf8BOM) { bytes = bytes.dropFirst(utf8BOM.count) }
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        scan(bytes) { byte, inString in
            if inString || !whitespace.contains(byte) { output.append(byte) }
        }
        return String(bytes: output, encoding: .utf8) ?? text
    }

    static func prettyPrint(_ text: String) -> String {
        var output: [UInt8] = []
        var depth = 0
        var previous = space
        func breakLine() {
            output.append(newline)
            output.append(contentsOf: repeatElement(space, count: depth * 2))
        }
        scan(minify(text).utf8) { byte, inString in
            let closes = !inString && (byte == closeBrace || byte == closeBracket)
            if closes { depth = max(0, depth - 1) }
            let opened = previous == openBrace || previous == openBracket
            // `{}` and `[]` stay on one line.
            if closes ? !opened : opened || previous == comma { breakLine() }
            output.append(byte)
            if !inString {
                if byte == openBrace || byte == openBracket { depth += 1 }
                if byte == colon { output.append(space) }
            }
            // String content never counts as structure.
            previous = inString ? quote : byte
        }
        return String(bytes: output, encoding: .utf8) ?? text
    }

    private struct Member {
        var key = ""
        var bytes: [UInt8] = []
    }

    /// Pretty-prints with each object's members in key order; duplicate keys keep their order.
    static func sortKeys(_ text: String) -> String {
        // The members of the document and of every container still open.
        var open = [[Member()]]
        scan(minify(text).utf8) { byte, inString in
            let isOpener = !inString && (byte == openBrace || byte == openBracket)
            let isCloser = !inString && (byte == closeBrace || byte == closeBracket)
            if isOpener {
                open.append([Member()])
            } else if !inString && byte == comma {
                open[open.count - 1].append(Member())
            } else if isCloser {
                var members = open.removeLast()
                if byte == closeBrace { members = sortedByKey(members) }
                var container = [byte == closeBrace ? openBrace : openBracket]
                container += members.map(\.bytes).joined(separator: [comma])
                container.append(byte)
                open[open.count - 1][open[open.count - 1].count - 1].bytes += container
            } else {
                let parent = open.count - 1
                let member = open[parent].count - 1
                if !inString && byte == colon {
                    open[parent][member].key = decodedString(open[parent][member].bytes)
                }
                open[parent][member].bytes.append(byte)
            }
        }
        let sorted = String(bytes: open[0][0].bytes, encoding: .utf8) ?? text
        return prettyPrint(sorted)
    }

    /// The order `JSONSerialization` writes with `.sortedKeys`.
    private static func sortedByKey(_ members: [Member]) -> [Member] {
        var members = members
        // The empty member after a trailing comma stays last.
        let trailing = members.last?.bytes.isEmpty == true ? members.popLast() : nil
        let locale = Locale(identifier: "")
        let sorted = members.enumerated().sorted { left, right in
            let order = left.element.key.compare(
                right.element.key, options: [.caseInsensitive, .numeric, .forcedOrdering],
                range: nil, locale: locale)
            return order == .orderedSame ? left.offset < right.offset : order == .orderedAscending
        }
        return sorted.map(\.element) + (trailing.map { [$0] } ?? [])
    }

    private static func decodedString(_ literal: [UInt8]) -> String {
        let value = try? JSONSerialization.jsonObject(
            with: Data(literal), options: .fragmentsAllowed)
        return value as? String ?? ""
    }

    /// Visits every byte, flagging those that belong to a string literal, quotes included.
    private static func scan(_ bytes: some Sequence<UInt8>, visit: (UInt8, Bool) -> Void) {
        var inString = false
        var escaped = false
        for byte in bytes {
            if !inString {
                inString = byte == quote
                visit(byte, inString)
                continue
            }
            visit(byte, true)
            if escaped {
                escaped = false
            } else if byte == backslash {
                escaped = true
            } else if byte == quote {
                inString = false
            }
        }
    }
}
