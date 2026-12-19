import Foundation
import GanchoKit
import SwiftUI

public enum MarkdownTableAlignment: String, Sendable, Equatable, Hashable, CaseIterable {
    case unspecified
    case left
    case center
    case right
}

public struct MarkdownTable: Sendable, Equatable, Hashable {
    public let headers: [String]
    public let alignments: [MarkdownTableAlignment]
    public let rows: [[String]]

    public init(
        headers: [String],
        alignments: [MarkdownTableAlignment],
        rows: [[String]]
    ) {
        let count = max(headers.count, alignments.count)
        self.headers =
            headers.count == count
            ? headers : headers + Array(repeating: "", count: count - headers.count)
        self.alignments =
            alignments.count == count
            ? alignments
            : alignments + Array(repeating: .unspecified, count: count - alignments.count)
        self.rows = rows
    }
}

public enum MarkdownPreviewBlock: Sendable, Equatable {
    case text(String)
    case table(MarkdownTable)
}

/// Pure, linear-time GitHub-flavored Markdown (GFM) pipe-table parser.
/// Splits a preview string into literal text runs and normalized tables while
/// respecting fenced code blocks, escaped pipes, uneven rows, and CRLF lines.
public enum MarkdownTableParser: Sendable {
    /// Bounds pathological inputs so SwiftUI `Grid` never receives hundreds of columns or thousands of rows.
    public static let maxColumns = 32
    public static let maxRows = 500
    public static let maxPreviewBytes = 20_000

    private struct LineSlice {
        let content: Substring
        let fullStart: String.Index
        let contentEnd: String.Index
    }

    private struct FenceState {
        let marker: Character
        let count: Int
    }

    public static func hasPreviewableTable(in source: String, kind: ClipContentKind) -> Bool {
        guard kind == .text || kind == .richText, source.utf8.count <= maxPreviewBytes else {
            return false
        }
        return containsTable(in: source)
    }

    public static func containsTable(in source: String) -> Bool {
        blocks(in: source).contains { block in
            if case .table = block { return true }
            return false
        }
    }

    public static func blocks(in source: String) -> [MarkdownPreviewBlock] {
        guard !source.isEmpty else { return [] }
        let lines = splitLines(source)
        guard !lines.isEmpty else { return [.text(source)] }

        var result: [MarkdownPreviewBlock] = []
        var foundTable = false
        var textStart: Int?
        var fence: FenceState?
        var index = 0

        while index < lines.count {
            let line = lines[index].content
            if let activeFence = fence {
                if textStart == nil { textStart = index }
                if closesFence(line, marker: activeFence.marker, minCount: activeFence.count) {
                    fence = nil
                }
                index += 1
                continue
            }

            if let opened = openingFence(line) {
                if textStart == nil { textStart = index }
                fence = opened
                index += 1
                continue
            }

            if let parsed = parseTable(in: lines, startingAt: index) {
                guard let table = parsed.table else {
                    // Oversized: keep the whole run as text so its rows are not rescanned.
                    textStart = textStart ?? index
                    index = parsed.nextIndex
                    continue
                }
                appendTextBlock(
                    from: textStart, to: index, in: lines, source: source,
                    beforeTable: true, into: &result)
                textStart = nil
                foundTable = true
                result.append(.table(table))
                index = parsed.nextIndex
                continue
            }

            if textStart == nil { textStart = index }
            index += 1
        }

        if !foundTable { return [.text(source)] }
        appendTextBlock(
            from: textStart, to: lines.count, in: lines, source: source,
            beforeTable: false, into: &result)
        return result
    }

    private static func appendTextBlock(
        from start: Int?, to endIndex: Int, in lines: [LineSlice], source: String,
        beforeTable: Bool, into result: inout [MarkdownPreviewBlock]
    ) {
        guard let start else { return }
        let hasPrecedingTable =
            result.last.map {
                if case .table = $0 { return true }
                return false
            } ?? false
        var lo = start
        var hi = endIndex
        if hasPrecedingTable {
            while lo < hi, trimHorizontalWhitespace(lines[lo].content).isEmpty { lo += 1 }
        }
        if beforeTable {
            while hi > lo, trimHorizontalWhitespace(lines[hi - 1].content).isEmpty { hi -= 1 }
        }
        guard lo < hi else { return }
        let slice = source[lines[lo].fullStart..<lines[hi - 1].contentEnd]
        result.append(.text(String(slice)))
    }

    /// Parses inline Markdown (`**bold**`, `*italic*`, `` `code` ``, links)
    /// into an `AttributedString` styled with Gancho's bundled fonts.
    public static func inlineAttributedString(
        _ source: String,
        style: PanelTextStyle,
        scale: CGFloat,
        isHeader: Bool
    ) -> AttributedString {
        guard !source.isEmpty else { return AttributedString() }
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace)
        var attributed =
            (try? AttributedString(markdown: source, options: options))
            ?? AttributedString(source)
        let baseWeight: Font.Weight = isHeader ? .semibold : .regular
        attributed.font = style.font(scale: scale, weight: baseWeight, design: .default)

        for run in attributed.runs {
            // Restrict untrusted clipboard links to web schemes so non-web URIs
            // (file://, shortcuts://, custom app schemes) never become clickable.
            if let link = run.link {
                let scheme = link.scheme?.lowercased()
                if scheme != "http", scheme != "https" {
                    attributed[run.range].link = nil
                }
            }
            guard let intent = run.inlinePresentationIntent else { continue }
            var font = style.font(
                scale: scale,
                weight: (isHeader || intent.contains(.stronglyEmphasized)) ? .semibold : .regular,
                design: intent.contains(.code) ? .monospaced : .default)
            if intent.contains(.emphasized) {
                font = font.italic()
            }
            attributed[run.range].font = font
        }
        return attributed
    }

    // MARK: - Table block parsing

    private static func parseTable(
        in lines: [LineSlice], startingAt start: Int
    ) -> (table: MarkdownTable?, nextIndex: Int)? {
        guard start + 1 < lines.count else { return nil }
        let headerLine = lines[start].content
        let delimiterLine = lines[start + 1].content

        guard leadingSpaces(headerLine) != nil,
            leadingSpaces(delimiterLine) != nil,
            !isUnpipedBlockInterrupt(headerLine),
            let alignments = parseDelimiterRow(delimiterLine),
            let headers = parseContentRow(headerLine),
            headers.count == alignments.count
        else { return nil }

        var rows: [[String]] = []
        var isOversized = false
        var rowIndex = start + 2
        while rowIndex < lines.count {
            let line = lines[rowIndex].content
            guard leadingSpaces(line) != nil,
                openingFence(line) == nil,
                !isUnpipedBlockInterrupt(line),
                let rawCells = parseContentRow(line)
            else { break }
            if rows.count < maxRows {
                rows.append(normalizedCells(rawCells, columnCount: alignments.count))
            } else {
                isOversized = true
            }
            rowIndex += 1
        }

        if isOversized { return (nil, rowIndex) }
        let table = MarkdownTable(headers: headers, alignments: alignments, rows: rows)
        return (table, rowIndex)
    }

    private static func normalizedCells(_ cells: [String], columnCount: Int) -> [String] {
        if cells.count == columnCount { return cells }
        if cells.count > columnCount { return Array(cells.prefix(columnCount)) }
        return cells + Array(repeating: "", count: columnCount - cells.count)
    }

    private static func parseDelimiterRow(_ line: Substring) -> [MarkdownTableAlignment]? {
        let trimmed = trimHorizontalWhitespace(line)
        guard !trimmed.isEmpty, hasUnescapedPipe(trimmed) else { return nil }
        let cells = splitRowCells(trimmed)
        guard !cells.isEmpty, cells.count <= maxColumns else { return nil }

        var alignments: [MarkdownTableAlignment] = []
        alignments.reserveCapacity(cells.count)
        for rawCell in cells {
            guard let alignment = parseDelimiterCell(rawCell) else { return nil }
            alignments.append(alignment)
        }
        return alignments
    }

    private static func parseDelimiterCell(_ rawCell: Substring) -> MarkdownTableAlignment? {
        var cell = trimHorizontalWhitespace(rawCell)
        guard !cell.isEmpty else { return nil }
        let hasLeft = cell.first == ":"
        if hasLeft { cell = cell.dropFirst() }
        let hasRight = cell.last == ":"
        if hasRight { cell = cell.dropLast() }
        guard !cell.isEmpty, cell.allSatisfy({ $0 == "-" }) else { return nil }
        switch (hasLeft, hasRight) {
        case (true, true): return .center
        case (true, false): return .left
        case (false, true): return .right
        case (false, false): return .unspecified
        }
    }

    private static func parseContentRow(_ line: Substring) -> [String]? {
        let trimmed = trimHorizontalWhitespace(line)
        guard !trimmed.isEmpty, hasUnescapedPipe(trimmed) else { return nil }
        let cells = splitRowCells(trimmed)
        guard !cells.isEmpty else { return nil }
        return cells.map { unescapePipes(trimHorizontalWhitespace($0)) }
    }

    /// Splits a trimmed row on unescaped `|` characters, stripping at most one
    /// outer pipe on each end while preserving escaped trailing pipes (`\|`).
    private static func splitRowCells(_ trimmed: Substring) -> [Substring] {
        var pipeIndices: [String.Index] = []
        var backslashRun = 0
        var index = trimmed.startIndex
        while index < trimmed.endIndex {
            let scalar = trimmed[index]
            if scalar == "\\" {
                backslashRun += 1
            } else if scalar == "|", backslashRun.isMultiple(of: 2) {
                pipeIndices.append(index)
                backslashRun = 0
            } else {
                backslashRun = 0
            }
            index = trimmed.index(after: index)
        }

        var segments: [Substring] = []
        segments.reserveCapacity(pipeIndices.count + 1)
        var segmentStart = trimmed.startIndex
        for pipeIndex in pipeIndices {
            segments.append(trimmed[segmentStart..<pipeIndex])
            segmentStart = trimmed.index(after: pipeIndex)
        }
        segments.append(trimmed[segmentStart..<trimmed.endIndex])

        if pipeIndices.first == trimmed.startIndex, !segments.isEmpty {
            segments.removeFirst()
        }
        if let lastPipe = pipeIndices.last,
            lastPipe == trimmed.index(before: trimmed.endIndex),
            !segments.isEmpty
        {
            segments.removeLast()
        }
        return segments
    }

    private static func unescapePipes(_ cell: Substring) -> String {
        var output = ""
        output.reserveCapacity(cell.count)
        var index = cell.startIndex
        while index < cell.endIndex {
            let ch = cell[index]
            if ch == "\\" {
                let next = cell.index(after: index)
                if next < cell.endIndex {
                    if cell[next] == "|" {
                        output.append("|")
                        index = cell.index(after: next)
                        continue
                    } else if cell[next] == "\\" {
                        output.append("\\\\")
                        index = cell.index(after: next)
                        continue
                    }
                }
            }
            output.append(ch)
            index = cell.index(after: index)
        }
        return output
    }

    // MARK: - Line and fence scanning

    /// Iterates `unicodeScalars` so `\r\n` is never fused into a single Character.
    private static func splitLines(_ source: String) -> [LineSlice] {
        let scalars = source.unicodeScalars
        var lines: [LineSlice] = []
        var lineStart = source.startIndex
        var index = scalars.startIndex

        while index < scalars.endIndex {
            let scalar = scalars[index]
            if scalar == "\n" {
                lines.append(
                    LineSlice(
                        content: source[lineStart..<index],
                        fullStart: lineStart, contentEnd: index))
                index = scalars.index(after: index)
                lineStart = index
            } else if scalar == "\r" {
                let contentEnd = index
                index = scalars.index(after: index)
                if index < scalars.endIndex, scalars[index] == "\n" {
                    index = scalars.index(after: index)
                }
                lines.append(
                    LineSlice(
                        content: source[lineStart..<contentEnd],
                        fullStart: lineStart, contentEnd: contentEnd))
                lineStart = index
            } else {
                index = scalars.index(after: index)
            }
        }

        if lineStart < source.endIndex {
            lines.append(
                LineSlice(
                    content: source[lineStart..<source.endIndex],
                    fullStart: lineStart, contentEnd: source.endIndex))
        }
        return lines
    }

    private static func leadingSpaces(_ line: Substring) -> Int? {
        var count = 0
        for scalar in line.unicodeScalars {
            if scalar == " " {
                count += 1
                if count > 3 { return nil }
            } else if scalar == "\t" {
                return nil
            } else {
                break
            }
        }
        return count
    }

    private static func trimHorizontalWhitespace(_ text: Substring) -> Substring {
        var start = text.startIndex
        var end = text.endIndex
        while start < end, text[start] == " " || text[start] == "\t" {
            start = text.index(after: start)
        }
        while end > start {
            let prev = text.index(before: end)
            guard text[prev] == " " || text[prev] == "\t" else { break }
            end = prev
        }
        return text[start..<end]
    }

    private static func hasUnescapedPipe(_ text: Substring) -> Bool {
        var backslashRun = 0
        for ch in text {
            if ch == "\\" {
                backslashRun += 1
            } else if ch == "|", backslashRun.isMultiple(of: 2) {
                return true
            } else {
                backslashRun = 0
            }
        }
        return false
    }

    private static func openingFence(_ line: Substring) -> FenceState? {
        guard leadingSpaces(line) != nil else { return nil }
        let trimmed = trimHorizontalWhitespace(line)
        guard let marker = trimmed.first, marker == "`" || marker == "~" else { return nil }
        let count = trimmed.prefix { $0 == marker }.count
        guard count >= 3 else { return nil }
        let info = trimmed.dropFirst(count)
        if marker == "`", info.contains("`") { return nil }
        return FenceState(marker: marker, count: count)
    }

    private static func closesFence(_ line: Substring, marker: Character, minCount: Int) -> Bool {
        guard leadingSpaces(line) != nil else { return false }
        let trimmed = trimHorizontalWhitespace(line)
        let count = trimmed.prefix { $0 == marker }.count
        guard count >= minCount else { return false }
        return trimHorizontalWhitespace(trimmed.dropFirst(count)).isEmpty
    }

    private static func isUnpipedBlockInterrupt(_ line: Substring) -> Bool {
        let trimmed = trimHorizontalWhitespace(line)
        guard !trimmed.hasPrefix("|") else { return false }
        if trimmed.hasPrefix(">") { return true }
        let hashes = trimmed.prefix { $0 == "#" }.count
        if (1...6).contains(hashes) {
            let rest = trimmed.dropFirst(hashes)
            return rest.isEmpty || rest.first == " " || rest.first == "\t"
        }
        return false
    }
}
