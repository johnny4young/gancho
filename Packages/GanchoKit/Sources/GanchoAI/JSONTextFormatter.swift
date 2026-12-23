import Foundation

/// Reformats JSON text without recursion or re-serialization: keys, strings and numbers are
/// copied byte for byte, and trailing commas are dropped. Callers validate with
/// `JSONSerialization` first.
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
    private static let tab = UInt8(ascii: "\t")
    private static let carriageReturn = UInt8(ascii: "\r")
    private static let keyLocale = NSLocale(localeIdentifier: "")
    /// The parser accepts one leading BOM, so it is not part of the document.
    private static let utf8BOM: [UInt8] = [0xEF, 0xBB, 0xBF]

    enum FormatterError: Error, Equatable {
        case tooLarge
    }

    static func minify(
        _ text: String, maximumBytes: Int = DevActions.maximumJSONBytes
    ) throws
        -> String
    {
        guard text.utf8.count <= maximumBytes else { throw FormatterError.tooLarge }
        return String(bytes: compactBytes(text), encoding: .utf8) ?? text
    }

    static func prettyPrint(
        _ text: String, maximumBytes: Int = DevActions.maximumJSONBytes
    ) throws
        -> String
    {
        guard text.utf8.count <= maximumBytes else { throw FormatterError.tooLarge }
        return String(
            bytes: try indented(compactBytes(text), maximumBytes: maximumBytes), encoding: .utf8)
            ?? text
    }

    /// Pretty-prints with each object's members in key order; duplicate keys keep their order.
    static func sortKeys(
        _ text: String, maximumBytes: Int = DevActions.maximumJSONBytes
    ) throws
        -> String
    {
        guard text.utf8.count <= maximumBytes else { throw FormatterError.tooLarge }
        let bytes = compactBytes(text)
        let objects = unsortedObjects(in: bytes)
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        // Ranges of `bytes` still to write, the next one last.
        var pending = [(range: bytes.indices, afterComma: false)]
        while let (range, afterComma) = pending.popLast() {
            if afterComma { output.append(comma) }
            var index = range.lowerBound
            while index < range.upperBound {
                // Braces inside strings are never in `objects`.
                guard bytes[index] == openBrace, let object = objects[index] else {
                    output.append(bytes[index])
                    index += 1
                    continue
                }
                output.append(openBrace)
                pending.append((object.close..<range.upperBound, false))
                for (position, member) in object.members.enumerated().reversed() {
                    pending.append((member, position > 0))
                }
                break
            }
        }
        return String(bytes: try indented(output, maximumBytes: maximumBytes), encoding: .utf8)
            ?? text
    }

    /// The text without insignificant whitespace, BOM or trailing commas.
    private static func compactBytes(_ text: String) -> [UInt8] {
        var bytes = text.utf8[...]
        if bytes.starts(with: utf8BOM) { bytes = bytes.dropFirst(utf8BOM.count) }
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        scan(bytes) { byte, inString in
            if !inString {
                if byte == space || byte == newline || byte == tab || byte == carriageReturn {
                    return
                }
                // The parser accepts `[1,]`; strict parsers do not.
                if byte == closeBrace || byte == closeBracket, output.last == comma {
                    output.removeLast()
                }
            }
            output.append(byte)
        }
        return output
    }

    private static func indented(_ compact: [UInt8], maximumBytes: Int) throws -> [UInt8] {
        var output: [UInt8] = []
        var depth = 0
        var previous = space
        func requireSpace(_ additional: Int) throws {
            guard additional >= 0, maximumBytes - output.count >= additional else {
                throw FormatterError.tooLarge
            }
        }
        func breakLine() throws {
            let (indent, overflow) = depth.multipliedReportingOverflow(by: 2)
            guard !overflow else { throw FormatterError.tooLarge }
            let (added, addOverflow) = indent.addingReportingOverflow(1)
            guard !addOverflow else { throw FormatterError.tooLarge }
            try requireSpace(added)
            output.append(newline)
            output.append(contentsOf: repeatElement(space, count: indent))
        }
        try scan(compact) { byte, inString in
            let closes = !inString && (byte == closeBrace || byte == closeBracket)
            if closes { depth = max(0, depth - 1) }
            let opened = previous == openBrace || previous == openBracket
            // `{}` and `[]` stay on one line.
            if closes ? !opened : opened || previous == comma { try breakLine() }
            try requireSpace(1)
            output.append(byte)
            if !inString {
                if byte == openBrace || byte == openBracket { depth += 1 }
                if byte == colon {
                    try requireSpace(1)
                    output.append(space)
                }
            }
            // String content never counts as structure.
            previous = inString ? quote : byte
        }
        return output
    }

    /// An object being read, or one whose members have to move. Members are ranges of the
    /// compact text, so sorting copies no values.
    private struct Object {
        var members: [Range<Int>] = []
        var colons: [Int] = []
        var memberStart: Int
        var close = 0

        mutating func endMember(at index: Int) {
            // Only objects have colons; array elements never move.
            guard !colons.isEmpty else { return }
            members.append(memberStart..<index)
            memberStart = index + 1
        }
    }

    /// Objects with two or more members, sorted, keyed by their opening brace.
    private static func unsortedObjects(in bytes: [UInt8]) -> [Int: Object] {
        var objects: [Int: Object] = [:]
        var open: [Object] = []
        var index = 0
        scan(bytes) { byte, inString in
            defer { index += 1 }
            if inString { return }
            switch byte {
            case openBrace, openBracket:
                open.append(Object(memberStart: index + 1))
            case colon:
                open[open.count - 1].colons.append(index)
            case comma:
                open[open.count - 1].endMember(at: index)
            case closeBrace, closeBracket:
                var object = open.removeLast()
                object.endMember(at: index)
                if object.members.count > 1 {
                    let start = object.members[0].lowerBound - 1
                    object.members = sortedByKey(object, in: bytes)
                    object.close = index
                    objects[start] = object
                }
            default:
                break
            }
        }
        return objects
    }

    /// The order `JSONSerialization` writes with `.sortedKeys`.
    private static func sortedByKey(_ object: Object, in bytes: [UInt8]) -> [Range<Int>] {
        zip(object.members, object.colons)
            .map { member, colon in
                // Bridged once: comparing native strings converts them on every call.
                (member: member, key: decodedString(bytes[member.lowerBound..<colon]) as NSString)
            }
            .sorted { left, right in
                let order = left.key.compare(
                    right.key as String,
                    options: [.caseInsensitive, .numeric, .forcedOrdering],
                    range: NSRange(location: 0, length: left.key.length), locale: keyLocale)
                return order == .orderedSame
                    ? left.member.lowerBound < right.member.lowerBound
                    : order == .orderedAscending
            }
            .map(\.member)
    }

    private static func decodedString(_ literal: ArraySlice<UInt8>) -> String {
        // Only an escape needs the parser.
        guard literal.contains(backslash) else {
            return String(bytes: literal.dropFirst().dropLast(), encoding: .utf8) ?? ""
        }
        let value = try? JSONSerialization.jsonObject(
            with: Data(literal), options: .fragmentsAllowed)
        return value as? String ?? ""
    }

    /// Visits every byte, flagging those that belong to a string literal, quotes included.
    private static func scan(
        _ bytes: some Sequence<UInt8>, visit: (UInt8, Bool) throws -> Void
    )
        rethrows
    {
        var inString = false
        var escaped = false
        for byte in bytes {
            if !inString {
                inString = byte == quote
                try visit(byte, inString)
                continue
            }
            try visit(byte, true)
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
