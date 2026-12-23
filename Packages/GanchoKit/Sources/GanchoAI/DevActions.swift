import CryptoKit
import Foundation
import GanchoKit

// DevActions is a compact registry plus pure transforms; splitting it would add
// indirection without improving this SwiftLint adoption.
// swiftlint:disable type_body_length

/// Developer actions pack: pure, offline, zero-network transforms over clip
/// text. The right actions surface automatically from the detected kind;
/// every action is also exposable as an App Intent (same functions, no
/// logic forks). Free tier on purpose — this is the word-of-mouth spear.
public enum DevActions {
    // swiftlint:enable type_body_length
    public enum ActionID: String, Sendable, CaseIterable {
        case decodeJWT
        case jsonPretty
        case jsonMinify
        case jsonSortKeys
        case base64Encode
        case base64Decode
        case parseURL
        case convertColor
        case uuidFormats
        case sha256Hex
        case sha1Hex
        case md5Hex
        case urlEncode
        case urlDecode
        case caseConvert
        case epochToDate
        case dateToEpoch
        case sortLines
        case dedupeLines
        case reverseLines
        case countStats
        case htmlEntityEncode
        case htmlEntityDecode
        case slugify
        case numberBaseConvert
        case jsonEscape
        case jsonUnescape
    }

    public struct Action: Identifiable, Sendable {
        public let id: ActionID
        /// English title; UI localizes via the String Catalog key.
        public let title: String
        public let transform: @Sendable (String) throws -> String
    }

    /// Input and formatted-output byte ceiling for JSON actions (1 MiB, matching
    /// `TextRecipeExecutor.maximumUTF8Bytes`).
    public static let maximumJSONBytes = 1_048_576

    public enum ActionError: Error, Equatable {
        case notApplicable(String)
        case tooLarge
    }

    /// The actions that make sense for a clip kind, in display order.
    public static func actions(for kind: ClipContentKind) -> [Action] {
        switch kind {
        case .jwt:
            [action(.decodeJWT)]
        case .json:
            [
                action(.jsonPretty), action(.jsonMinify), action(.jsonSortKeys),
                action(.jsonEscape), action(.base64Encode)
            ]
        case .url:
            [
                action(.parseURL), action(.urlEncode), action(.urlDecode),
                action(.base64Encode)
            ]
        case .color:
            [action(.convertColor)]
        case .uuid:
            [action(.uuidFormats)]
        case .date:
            [action(.dateToEpoch)]
        case .text:
            [
                action(.caseConvert), action(.slugify), action(.countStats),
                action(.sortLines), action(.dedupeLines), action(.reverseLines),
                action(.epochToDate), action(.numberBaseConvert),
                action(.urlEncode), action(.htmlEntityEncode),
                action(.base64Encode), action(.base64Decode), action(.sha256Hex)
            ]
        case .code:
            [
                action(.jsonEscape), action(.jsonUnescape),
                action(.htmlEntityEncode), action(.htmlEntityDecode),
                action(.urlEncode), action(.urlDecode),
                action(.caseConvert), action(.countStats),
                action(.sortLines), action(.dedupeLines),
                action(.base64Encode), action(.base64Decode),
                action(.sha256Hex), action(.sha1Hex), action(.md5Hex)
            ]
        default:
            []
        }
    }

    // The registry is one switch by design so App Intents and UI lists cannot
    // drift from the transform definitions.
    // swiftlint:disable:next cyclomatic_complexity
    public static func action(_ id: ActionID) -> Action {
        switch id {
        case .decodeJWT:
            Action(id: id, title: "Decode JWT", transform: decodeJWT)
        case .jsonPretty:
            Action(id: id, title: "Pretty-print JSON", transform: jsonPretty)
        case .jsonMinify:
            Action(id: id, title: "Minify JSON", transform: jsonMinify)
        case .jsonSortKeys:
            Action(id: id, title: "Sort JSON keys", transform: jsonSortKeys)
        case .base64Encode:
            Action(id: id, title: "Base64 encode", transform: base64Encode)
        case .base64Decode:
            Action(id: id, title: "Base64 decode", transform: base64Decode)
        case .parseURL:
            Action(id: id, title: "Parse URL", transform: parseURL)
        case .convertColor:
            Action(id: id, title: "Convert color", transform: convertColor)
        case .uuidFormats:
            Action(id: id, title: "UUID formats", transform: uuidFormats)
        case .sha256Hex:
            Action(id: id, title: "SHA-256 hash", transform: sha256Hex)
        case .sha1Hex:
            Action(id: id, title: "SHA-1 hash", transform: sha1Hex)
        case .md5Hex:
            Action(id: id, title: "MD5 hash", transform: md5Hex)
        case .urlEncode:
            Action(id: id, title: "URL encode", transform: urlEncode)
        case .urlDecode:
            Action(id: id, title: "URL decode", transform: urlDecode)
        case .caseConvert:
            Action(id: id, title: "Convert case", transform: caseConvert)
        case .epochToDate:
            Action(id: id, title: "Epoch to date", transform: epochToDate)
        case .dateToEpoch:
            Action(id: id, title: "Date to epoch", transform: dateToEpoch)
        case .sortLines:
            Action(id: id, title: "Sort lines", transform: sortLines)
        case .dedupeLines:
            Action(id: id, title: "Dedupe lines", transform: dedupeLines)
        case .reverseLines:
            Action(id: id, title: "Reverse lines", transform: reverseLines)
        case .countStats:
            Action(id: id, title: "Count stats", transform: countStats)
        case .htmlEntityEncode:
            Action(id: id, title: "HTML-entity encode", transform: htmlEntityEncode)
        case .htmlEntityDecode:
            Action(id: id, title: "HTML-entity decode", transform: htmlEntityDecode)
        case .slugify:
            Action(id: id, title: "Slugify", transform: slugify)
        case .numberBaseConvert:
            Action(id: id, title: "Convert number base", transform: numberBaseConvert)
        case .jsonEscape:
            Action(id: id, title: "JSON-escape string", transform: jsonEscape)
        case .jsonUnescape:
            Action(id: id, title: "JSON-unescape string", transform: jsonUnescape)
        }
    }

    /// Runs one action by id — the single entry point App Intents share
    /// with the UI.
    public static func run(_ id: ActionID, on text: String) throws -> String {
        try action(id).transform(text)
    }

    // MARK: - Transforms

    static func decodeJWT(_ text: String) throws -> String {
        let segments = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".")
        guard segments.count == 3,
            let header = decodeBase64URLJSON(String(segments[0])),
            let claims = decodeBase64URLJSON(String(segments[1]))
        else { throw ActionError.notApplicable("not a decodable JWT") }

        var output = "HEADER\n\(header)\n\nCLAIMS\n\(claims)"
        if let object = jsonObject(claims) as? [String: Any],
            let exp = object["exp"] as? TimeInterval
        {
            let date = Date(timeIntervalSince1970: exp)
            let formatter = ISO8601DateFormatter()
            let expired = date < .now ? " — EXPIRED" : ""
            output += "\n\nexp: \(formatter.string(from: date))\(expired)"
        }
        return output
    }

    /// Slashes stay literal: `\/` is legal JSON but mangles every URL on screen.
    private static let prettyJSON: JSONSerialization.WritingOptions = [
        .prettyPrinted, .sortedKeys, .withoutEscapingSlashes
    ]

    static func jsonPretty(_ text: String) throws -> String {
        try reformatJSON(text) { try JSONTextFormatter.prettyPrint($0) }
    }

    static func jsonMinify(_ text: String) throws -> String {
        try reformatJSON(text) { try JSONTextFormatter.minify($0) }
    }

    static func jsonSortKeys(_ text: String) throws -> String {
        try reformatJSON(text) { try JSONTextFormatter.sortKeys($0) }
    }

    private static func reformatJSON(
        _ text: String, with format: (String) throws -> String
    ) throws
        -> String
    {
        guard text.utf8.count <= maximumJSONBytes else {
            throw ActionError.tooLarge
        }
        guard jsonObject(text) != nil else {
            throw ActionError.notApplicable("not valid JSON")
        }
        do {
            return try format(text)
        } catch JSONTextFormatter.FormatterError.tooLarge {
            throw ActionError.tooLarge
        }
    }

    static func base64Encode(_ text: String) throws -> String {
        Data(text.utf8).base64EncodedString()
    }

    static func base64Decode(_ text: String) throws -> String {
        guard
            let data = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)),
            let decoded = String(data: data, encoding: .utf8)
        else { throw ActionError.notApplicable("not base64 text") }
        return decoded
    }

    static func parseURL(_ text: String) throws -> String {
        guard
            let components = URLComponents(
                string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
            components.scheme != nil
        else { throw ActionError.notApplicable("not a URL") }
        var lines: [String] = []
        lines.append("scheme: \(components.scheme ?? "")")
        if let host = components.host { lines.append("host: \(host)") }
        if let port = components.port { lines.append("port: \(port)") }
        if !components.path.isEmpty { lines.append("path: \(components.path)") }
        if let items = components.queryItems, !items.isEmpty {
            lines.append("query:")
            for item in items {
                lines.append("  \(item.name) = \(item.value ?? "")")
            }
        }
        if let fragment = components.fragment { lines.append("fragment: \(fragment)") }
        return lines.joined(separator: "\n")
    }

    static func convertColor(_ text: String) throws -> String {
        guard let color = ColorValue.parse(text) else {
            throw ActionError.notApplicable("not a parseable color")
        }
        return """
            hex: \(color.hex)
            rgb: \(color.rgb)
            hsl: \(color.hsl)
            swift: \(color.swift)
            """
    }

    static func uuidFormats(_ text: String) throws -> String {
        guard let uuid = UUID(uuidString: text.trimmingCharacters(in: .whitespacesAndNewlines))
        else { throw ActionError.notApplicable("not a UUID") }
        let canonical = uuid.uuidString
        return """
            upper: \(canonical)
            lower: \(canonical.lowercased())
            compact: \(canonical.replacingOccurrences(of: "-", with: "").lowercased())
            """
    }

    static func sha256Hex(_ text: String) throws -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func sha1Hex(_ text: String) throws -> String {
        Insecure.SHA1.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func md5Hex(_ text: String) throws -> String {
        Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func urlEncode(_ text: String) throws -> String {
        // RFC 3986 unreserved characters only — everything else gets escaped.
        let unreserved = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
                + "abcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let encoded = text.addingPercentEncoding(withAllowedCharacters: unreserved)
        else { throw ActionError.notApplicable("could not percent-encode") }
        return encoded
    }

    static func urlDecode(_ text: String) throws -> String {
        guard let decoded = text.removingPercentEncoding
        else { throw ActionError.notApplicable("not valid percent-encoding") }
        return decoded
    }

    static func caseConvert(_ text: String) throws -> String {
        let words = splitWords(text)
        guard !words.isEmpty else { throw ActionError.notApplicable("no words to convert") }
        let lower = words.map { $0.lowercased() }
        let capitalized = lower.map { $0.prefix(1).uppercased() + String($0.dropFirst()) }
        let camel = ([lower[0]] + capitalized.dropFirst()).joined()
        return """
            camel: \(camel)
            snake: \(lower.joined(separator: "_"))
            kebab: \(lower.joined(separator: "-"))
            title: \(capitalized.joined(separator: " "))
            upper: \(words.joined(separator: " ").uppercased())
            lower: \(lower.joined(separator: " "))
            """
    }

    static func epochToDate(_ text: String) throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let raw = Int64(trimmed), raw > 0 else {
            throw ActionError.notApplicable("not a Unix timestamp")
        }
        // 12+ digit values are read as milliseconds, shorter ones as seconds.
        let seconds = raw >= 100_000_000_000 ? Double(raw) / 1000 : Double(raw)
        guard seconds < 253_402_300_800 else {  // before year 10000
            throw ActionError.notApplicable("not a plausible Unix timestamp")
        }
        let date = Date(timeIntervalSince1970: seconds)
        let utc = ISO8601DateFormatter()
        let local = ISO8601DateFormatter()
        local.timeZone = .current
        return """
            utc: \(utc.string(from: date))
            local: \(local.string(from: date))
            """
    }

    static func dateToEpoch(_ text: String) throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let plain = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = plain.date(from: trimmed) ?? fractional.date(from: trimmed)
        else { throw ActionError.notApplicable("not an ISO-8601 date") }
        let millis = Int64((date.timeIntervalSince1970 * 1000).rounded())
        return """
            seconds: \(millis / 1000)
            milliseconds: \(millis)
            """
    }

    static func sortLines(_ text: String) throws -> String {
        try splitLines(text).sorted().joined(separator: "\n")
    }

    /// Stable: keeps the first occurrence of each line, in original order.
    static func dedupeLines(_ text: String) throws -> String {
        var seen = Set<String>()
        return try splitLines(text).filter { seen.insert($0).inserted }
            .joined(separator: "\n")
    }

    static func reverseLines(_ text: String) throws -> String {
        try splitLines(text).reversed().joined(separator: "\n")
    }

    static func countStats(_ text: String) throws -> String {
        let lineCount = text.isEmpty ? 0 : logicalLines(in: text).count
        let wordCount = text.split(whereSeparator: { $0.isWhitespace }).count
        return """
            lines: \(lineCount)
            words: \(wordCount)
            characters: \(text.count)
            bytes: \(text.utf8.count)
            """
    }

    static func htmlEntityEncode(_ text: String) throws -> String {
        var output = ""
        for char in text {
            switch char {
            case "&": output += "&amp;"
            case "<": output += "&lt;"
            case ">": output += "&gt;"
            case "\"": output += "&quot;"
            case "'": output += "&#39;"
            default: output.append(char)
            }
        }
        return output
    }

    static func htmlEntityDecode(_ text: String) throws -> String {
        var output = ""
        var index = text.startIndex
        while index < text.endIndex {
            let char = text[index]
            let windowEnd =
                text.index(index, offsetBy: 12, limitedBy: text.endIndex) ?? text.endIndex
            guard char == "&",
                let semicolon = text[index..<windowEnd].firstIndex(of: ";")
            else {
                output.append(char)
                index = text.index(after: index)
                continue
            }
            let body = String(text[text.index(after: index)..<semicolon])
            if let decoded = decodeEntity(body) {
                output.append(decoded)
                index = text.index(after: semicolon)
            } else {
                // Not an entity we know — keep the ampersand literal.
                output.append(char)
                index = text.index(after: index)
            }
        }
        return output
    }

    static func slugify(_ text: String) throws -> String {
        let folded = text.folding(
            options: [.diacriticInsensitive, .caseInsensitive],
            locale: Locale(identifier: "en_US_POSIX"))
        var slug = ""
        var pendingHyphen = false
        for char in folded.lowercased() {
            if char.isASCII, char.isLetter || char.isNumber {
                if pendingHyphen, !slug.isEmpty { slug.append("-") }
                pendingHyphen = false
                slug.append(char)
            } else {
                pendingHyphen = true
            }
        }
        guard !slug.isEmpty else { throw ActionError.notApplicable("no letters or digits") }
        return slug
    }

    static func numberBaseConvert(_ text: String) throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var body = trimmed[...]
        let negative = body.hasPrefix("-")
        if negative { body = body.dropFirst() }
        let parsed: UInt64? =
            if body.hasPrefix("0x") {
                UInt64(body.dropFirst(2), radix: 16)
            } else if body.hasPrefix("0b") {
                UInt64(body.dropFirst(2), radix: 2)
            } else if body.hasPrefix("0o") {
                UInt64(body.dropFirst(2), radix: 8)
            } else {
                UInt64(body, radix: 10)
            }
        guard let value = parsed else { throw ActionError.notApplicable("not an integer") }
        let sign = negative ? "-" : ""
        return """
            dec: \(sign)\(value)
            hex: \(sign)0x\(String(value, radix: 16))
            bin: \(sign)0b\(String(value, radix: 2))
            oct: \(sign)0o\(String(value, radix: 8))
            """
    }

    static func jsonEscape(_ text: String) throws -> String {
        // Serialize as a one-element array, then strip the brackets — gives
        // the bare string literal without hand-rolled escaping rules.
        guard
            let data = try? JSONSerialization.data(
                withJSONObject: [text], options: [.withoutEscapingSlashes]),
            let wrapped = String(data: data, encoding: .utf8),
            wrapped.count >= 2
        else { throw ActionError.notApplicable("could not JSON-escape") }
        return String(wrapped.dropFirst().dropLast())
    }

    static func jsonUnescape(_ text: String) throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let data = Data("[\(trimmed)]".utf8)
        guard trimmed.count >= 2, trimmed.hasPrefix("\""), trimmed.hasSuffix("\""),
            let strings = (try? JSONSerialization.jsonObject(with: data)) as? [String],
            strings.count == 1
        else { throw ActionError.notApplicable("not a JSON string literal") }
        return strings[0]
    }

    // MARK: - Helpers

    /// Splits into words on non-alphanumerics and lower→upper camel humps.
    private static func splitWords(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        var previous: Character?
        for char in text {
            guard char.isLetter || char.isNumber else {
                if !current.isEmpty { words.append(current) }
                current = ""
                previous = nil
                continue
            }
            if let previous, previous.isLowercase || previous.isNumber, char.isUppercase,
                !current.isEmpty
            {
                words.append(current)
                current = ""
            }
            current.append(char)
            previous = char
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    private static func splitLines(_ text: String) throws -> [String] {
        let lines = logicalLines(in: text).map(String.init)
        guard lines.count > 1 else {
            throw ActionError.notApplicable("needs more than one line")
        }
        return lines
    }

    /// Split newline graphemes, so CRLF is one separator and empty lines survive.
    private static func logicalLines(in text: String) -> [Substring] {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    }

    /// `body` is the text between `&` and `;` — named or numeric entity.
    private static func decodeEntity(_ body: String) -> Character? {
        let named: [String: Character] = [
            "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}"
        ]
        if body.hasPrefix("#x") || body.hasPrefix("#X") {
            guard let value = UInt32(body.dropFirst(2), radix: 16),
                let scalar = Unicode.Scalar(value)
            else { return nil }
            return Character(scalar)
        }
        if body.hasPrefix("#") {
            guard let value = UInt32(body.dropFirst(), radix: 10),
                let scalar = Unicode.Scalar(value)
            else { return nil }
            return Character(scalar)
        }
        return named[body]
    }

    private static func jsonObject(_ text: String) -> Any? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    private static func decodeBase64URLJSON(_ segment: String) -> String? {
        var base64 =
            segment
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while !base64.count.isMultiple(of: 4) { base64.append("=") }
        guard let data = Data(base64Encoded: base64),
            let object = try? JSONSerialization.jsonObject(with: data),
            let pretty = try? JSONSerialization.data(
                withJSONObject: object, options: Self.prettyJSON)
        else { return nil }
        return String(data: pretty, encoding: .utf8)
    }
}
