import Foundation

/// {placeholder} templates for snippets: parse them, fill them, paste the
/// result. Fields ask for a value, with an optional default (`{name:World}`),
/// and repeat as one. `{clipboard}`, `{clipboard offset=1}`, `{date}`,
/// `{date +2d}` and `{cursor}` fill themselves, and `| trim` or `| uppercase`
/// can follow any of them but the cursor. `\{` and `\}` escape literal braces
/// (with backslash-run parity before braces); anything else stays literal.
public enum SnippetTemplate {
    public struct Field: Sendable, Equatable, Identifiable {
        public var id: String { name }
        public let name: String
        public let defaultValue: String?
    }

    public enum Placeholder: Sendable, Equatable {
        case field(name: String, defaultValue: String?)
        /// 0 is the clipboard now; 1 and up count back through history.
        case clipboard(offset: Int)
        /// Days from today.
        case date(dayOffset: Int)
        case cursor
    }

    public enum Modifier: String, Sendable, CaseIterable {
        case trim, uppercase

        func apply(to text: String) -> String {
            switch self {
            case .trim: text.trimmingCharacters(in: .whitespacesAndNewlines)
            case .uppercase: text.uppercased()
            }
        }
    }

    public struct Token: Sendable, Equatable {
        public let range: Range<String.Index>
        public let placeholder: Placeholder
        public let modifiers: [Modifier]
    }

    public struct Rendered: Sendable, Equatable {
        public let text: String
        /// Characters between the first `{cursor}` and the end; nil without one.
        public let charactersAfterCursor: Int?

        public init(text: String, charactersAfterCursor: Int?) {
            self.text = text
            self.charactersAfterCursor = charactersAfterCursor
        }
    }

    private enum Segment {
        case literal(String)
        case token(Token)
    }

    /// Every placeholder, in order.
    public static func tokens(in template: String) -> [Token] {
        scan(template).compactMap { segment in
            if case .token(let token) = segment { return token }
            return nil
        }
    }

    /// Whether a newly created or promoted snippet should default to literal mode:
    /// code without a reserved placeholder, and any text whose `\{` or `\}` would
    /// lose its backslash with nothing to fill, such as a regex classified as text.
    public static func shouldDefaultToLiteral(kind: ClipContentKind, text: String) -> Bool {
        let tokens = tokens(in: text)
        guard kind == .code else {
            return tokens.isEmpty && (text.contains(#"\{"#) || text.contains(#"\}"#))
        }
        return !tokens.contains { token in
            switch token.placeholder {
            case .clipboard, .date, .cursor: true
            case .field: false
            }
        }
    }

    private static func scan(_ template: String) -> [Segment] {
        var segments: [Segment] = []
        var i = template.startIndex
        let end = template.endIndex
        while i < end {
            let char = template[i]
            if char == "\\" {
                let (text, next) = consumeBackslashes(in: template, from: i)
                if !text.isEmpty { segments.append(.literal(text)) }
                i = next
            } else if char == "{" {
                if let token = consumeToken(in: template, from: i) {
                    segments.append(.token(token))
                    i = token.range.upperBound
                } else {
                    segments.append(.literal("{"))
                    i = template.index(after: i)
                }
            } else {
                var j = template.index(after: i)
                while j < end, template[j] != "\\", template[j] != "{" {
                    j = template.index(after: j)
                }
                segments.append(.literal(String(template[i..<j])))
                i = j
            }
        }
        return segments
    }

    /// Backslash runs directly before `{` or `}` collapse pairs (`k / 2`); an odd
    /// count escapes the brace. Backslash runs elsewhere stay verbatim.
    private static func consumeBackslashes(
        in template: String, from start: String.Index
    ) -> (text: String, next: String.Index) {
        var runEnd = start
        var count = 0
        while runEnd < template.endIndex, template[runEnd] == "\\" {
            runEnd = template.index(after: runEnd)
            count += 1
        }
        guard runEnd < template.endIndex,
            template[runEnd] == "{" || template[runEnd] == "}"
        else {
            return (String(template[start..<runEnd]), runEnd)
        }
        let slashes = String(repeating: "\\", count: count / 2)
        if !count.isMultiple(of: 2) {
            return (slashes + String(template[runEnd]), template.index(after: runEnd))
        }
        return (slashes, runEnd)
    }

    private static func consumeToken(in template: String, from open: String.Index) -> Token? {
        let afterOpen = template.index(after: open)
        var j = afterOpen
        while j < template.endIndex, template[j] != "{", template[j] != "}" {
            j = template.index(after: j)
        }
        guard j < template.endIndex, template[j] == "}",
            let parsed = parse(template[afterOpen..<j])
        else { return nil }
        return Token(
            range: open..<template.index(after: j), placeholder: parsed.0, modifiers: parsed.1)
    }

    private static func parse(_ inner: Substring) -> (Placeholder, [Modifier])? {
        var rest = inner
        var modifiers: [Modifier] = []
        // Only known modifiers count, so an old `{name:a|b}` keeps its default.
        while let bar = rest.lastIndex(of: "|"),
            let modifier = Modifier(
                rawValue: rest[rest.index(after: bar)...]
                    .trimmingCharacters(in: .whitespacesAndNewlines))
        {
            modifiers.insert(modifier, at: 0)
            rest = rest[..<bar]
            // The space before the bar separates; it isn't part of a default.
            while rest.last?.isWhitespace == true { rest = rest.dropLast() }
        }
        let head = rest.trimmingCharacters(in: .whitespaces)
        if head == "cursor" { return modifiers.isEmpty ? (.cursor, []) : nil }
        if let placeholder = selfFilling(head) { return (placeholder, modifiers) }
        return field(rest).map { ($0, modifiers) }
    }

    private static func selfFilling(_ head: String) -> Placeholder? {
        if head == "clipboard" { return .clipboard(offset: 0) }
        if head == "date" { return .date(dayOffset: 0) }
        if head.hasPrefix("clipboard offset="),
            let offset = number(head.dropFirst("clipboard offset=".count), maxDigits: 3)
        {
            return .clipboard(offset: offset)
        }
        guard head.hasPrefix("date "), head.hasSuffix("d") else { return nil }
        let amount = head.dropFirst("date ".count).dropLast()
        guard let sign = amount.first, sign == "+" || sign == "-",
            let days = number(amount.dropFirst(), maxDigits: 4)
        else { return nil }
        return .date(dayOffset: sign == "+" ? days : -days)
    }

    private static func number(_ digits: Substring, maxDigits: Int) -> Int? {
        guard !digits.isEmpty, digits.count <= maxDigits,
            digits.allSatisfy({ $0.isASCII && $0.isNumber })
        else { return nil }
        return Int(digits)
    }

    private static func field(_ text: Substring) -> Placeholder? {
        let colon = text.firstIndex(of: ":")
        let rawName = colon.map { text[..<$0] } ?? text
        guard !rawName.isEmpty,
            rawName.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_ ".contains($0)) })
        else { return nil }
        // Leading whitespace before `:` distinguishes CSS blocks (`{ color: red }`) from fields.
        if colon != nil, rawName.first == " " { return nil }
        let name = rawName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        return .field(
            name: name,
            defaultValue: colon.map { String(text[text.index(after: $0)...]) })
    }

    /// Fields in first-appearance order, deduplicated by name.
    /// When a field repeats, the first non-nil default is adopted.
    public static func fields(in template: String) -> [Field] {
        var order: [String] = []
        var indexByName: [String: Int] = [:]
        var defaults: [String?] = []
        for token in tokens(in: template) {
            guard case .field(let name, let defaultValue) = token.placeholder, !name.isEmpty else {
                continue
            }
            if let index = indexByName[name] {
                if defaults[index] == nil, let defaultValue {
                    defaults[index] = defaultValue
                }
            } else {
                indexByName[name] = order.count
                order.append(name)
                defaults.append(defaultValue)
            }
        }
        return zip(order, defaults).map { Field(name: $0, defaultValue: $1) }
    }

    /// The day offsets of its date placeholders, each once, in order.
    public static func dateOffsets(in template: String) -> [Int] {
        var seen = Set<Int>()
        return tokens(in: template).compactMap { token in
            guard case .date(let dayOffset) = token.placeholder, seen.insert(dayOffset).inserted
            else { return nil }
            return dayOffset
        }
    }

    /// The clipboard offsets to read before filling, each once, in order.
    public static func clipboardOffsets(in template: String) -> [Int] {
        var seen = Set<Int>()
        return tokens(in: template).compactMap { token in
            guard case .clipboard(let offset) = token.placeholder, seen.insert(offset).inserted
            else { return nil }
            return offset
        }
    }

    /// Whether it needs the fill sheet: a field to type or a date to pick.
    public static func needsFilling(_ template: String) -> Bool {
        !fields(in: template).isEmpty || !dateOffsets(in: template).isEmpty
    }

    public static func isTemplate(_ text: String) -> Bool {
        !tokens(in: text).isEmpty
    }

    /// How a date placeholder reads in the sheet.
    public static func dateLabel(dayOffset: Int) -> String {
        switch dayOffset {
        case 0: "{date}"
        case 1...: "{date +\(dayOffset)d}"
        default: "{date \(dayOffset)d}"
        }
    }

    public static func defaultDate(
        dayOffset: Int, now: Date = .now, calendar: Calendar = .current
    ) -> Date {
        calendar.date(byAdding: .day, value: dayOffset, to: now) ?? now
    }

    /// Fills every occurrence; an omitted field falls back to its default, or
    /// stays verbatim when it has neither a value nor a default.
    public static func fill(_ template: String, values: [String: String]) -> String {
        render(template, values: values).text
    }

    /// The final text. `keepingDeferred` leaves the clipboard and the cursor as
    /// written, for a preview that must not read the clipboard.
    public static func render(
        _ template: String, values: [String: String] = [:], dates: [Int: Date] = [:],
        clipboard: [Int: String] = [:], keepingDeferred: Bool = false, now: Date = .now,
        calendar: Calendar = .current
    ) -> Rendered {
        var result = ""
        var cursorOffset: Int?
        for segment in scan(template) {
            switch segment {
            case .literal(let text):
                result += text
            case .token(let token):
                let value: String
                switch token.placeholder {
                case .field(let name, let defaultValue):
                    guard let resolved = values[name] ?? defaultValue else {
                        result += template[token.range]
                        continue
                    }
                    value = resolved
                case .date(let dayOffset):
                    let date =
                        dates[dayOffset]
                        ?? defaultDate(dayOffset: dayOffset, now: now, calendar: calendar)
                    value = date.formatted(date: .abbreviated, time: .omitted)
                case .clipboard(let offset):
                    if keepingDeferred {
                        result += template[token.range]
                        continue
                    }
                    value = clipboard[offset] ?? ""
                case .cursor:
                    if keepingDeferred {
                        result += template[token.range]
                    } else if cursorOffset == nil {
                        cursorOffset = result.utf16.count
                    }
                    continue
                }
                result += token.modifiers.reduce(value) { $1.apply(to: $0) }
            }
        }
        return Rendered(
            text: result,
            charactersAfterCursor: cursorOffset.map {
                result[String.Index(utf16Offset: $0, in: result)...].count
            })
    }

    /// Where a `| modifier` goes for this caret: before the closing brace of the
    /// placeholder holding it or ending at it, in UTF-16 offsets. Nil elsewhere.
    public static func modifierInsertionPoint(in template: String, caret: Int) -> Int? {
        for token in tokens(in: template) where token.placeholder != .cursor {
            let start = token.range.lowerBound.utf16Offset(in: template)
            let end = token.range.upperBound.utf16Offset(in: template)
            if caret > start, caret <= end { return end - 1 }
        }
        return nil
    }
}
