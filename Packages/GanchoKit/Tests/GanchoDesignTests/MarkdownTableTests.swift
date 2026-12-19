import Foundation
import SwiftUI
import Testing

@testable import GanchoDesign

@Suite("MarkdownTableParser — GFM pipe tables")
struct MarkdownTableTests {
    private struct ExpectedTableError: Error {}

    private func firstTable(in markdown: String) throws -> MarkdownTable {
        let blocks = MarkdownTableParser.blocks(in: markdown)
        let first = try #require(blocks.first)
        #expect(blocks.count == 1)
        guard case .table(let table) = first else {
            Issue.record("Expected a single table block, got \(blocks)")
            throw ExpectedTableError()
        }
        return table
    }

    @Test("Parses standard GFM table with headers, alignments, and body rows")
    func standardTable() throws {
        let markdown = """
            | Name | Role | Score | Notes |
            | :--- | :---: | ---: | --- |
            | Alice | Engineer | 98 | Lead |
            | Bob | Designer | 92 | UX |
            """

        let table = try firstTable(in: markdown)
        #expect(table.headers == ["Name", "Role", "Score", "Notes"])
        #expect(table.alignments == [.left, .center, .right, .unspecified])
        #expect(
            table.rows == [
                ["Alice", "Engineer", "98", "Lead"],
                ["Bob", "Designer", "92", "UX"]
            ])
        #expect(MarkdownTableParser.containsTable(in: markdown))
    }

    @Test("Preserves surrounding prose and multiple tables in document order")
    func mixedProseAndTables() {
        let markdown = """
            Summary before table.

            | Key | Value |
            | --- | --- |
            | env | prod |

            Middle paragraph.

            Line two of middle.

            | A | B |
            | :- | -: |
            | 1 | 2 |

            Closing note.
            """

        let blocks = MarkdownTableParser.blocks(in: markdown)
        #expect(
            blocks == [
                .text("Summary before table."),
                .table(
                    MarkdownTable(
                        headers: ["Key", "Value"],
                        alignments: [.unspecified, .unspecified],
                        rows: [["env", "prod"]]
                    )),
                .text("Middle paragraph.\n\nLine two of middle."),
                .table(
                    MarkdownTable(
                        headers: ["A", "B"],
                        alignments: [.left, .right],
                        rows: [["1", "2"]]
                    )),
                .text("Closing note.")
            ])
    }

    @Test("Supports tables without outer pipes and single-hyphen delimiters")
    func noOuterPipesAndSingleHyphen() throws {
        let markdown = """
            Item | Qty
            - | -:
            Apples | 4
            """

        let table = try firstTable(in: markdown)
        #expect(table.headers == ["Item", "Qty"])
        #expect(table.alignments == [.unspecified, .right])
        #expect(table.rows == [["Apples", "4"]])
    }

    @Test("Supports single-column tables with pipes, both header-only and with body rows")
    func singleColumnAndHeaderOnly() throws {
        let headerOnly = """
            | Status |
            | :---: |
            """
        let table = try firstTable(in: headerOnly)
        #expect(table.headers == ["Status"])
        #expect(table.alignments == [.center])
        #expect(table.rows.isEmpty)

        let withRows = """
            | Status |
            | :---: |
            | Ready |
            | Queued |
            """
        let populated = try firstTable(in: withRows)
        #expect(populated.headers == ["Status"])
        #expect(populated.rows == [["Ready"], ["Queued"]])
    }

    @Test("Handles escaped pipes and backslashes without mis-splitting cells")
    func escapedPipesAndBackslashes() throws {
        let markdown = #"""
            | Key \| Alias | Expr | Path |
            | --- | --- | --- |
            | a | x \| y | C:\Users\alice |
            | b | trailing \|
            | \| leading | mid \\| end |
            | c | escaped \\\| pipe | ok |
            """#

        let table = try firstTable(in: markdown)
        #expect(table.headers == ["Key | Alias", "Expr", "Path"])
        #expect(
            table.rows == [
                ["a", "x | y", #"C:\Users\alice"#],
                ["b", "trailing |", ""],
                ["| leading", #"mid \\"#, "end"],
                ["c", #"escaped \\| pipe"#, "ok"]
            ])
    }

    @Test("Normalizes uneven body columns by padding short rows and truncating extra cells")
    func unevenColumns() throws {
        let markdown = """
            | A | B | C |
            | --- | --- | --- |
            | 1 | 2
            | 1 | 2 | 3 | 4 | 5 |
            | 1 |
            """

        let table = try firstTable(in: markdown)
        #expect(
            table.rows == [
                ["1", "2", ""],
                ["1", "2", "3"],
                ["1", "", ""]
            ])
    }

    @Test("Preserves empty cells across leading, middle, and adjacent-pipe positions")
    func emptyCells() throws {
        let markdown = """
            | | Middle | |
            | --- | --- | --- |
            | | value | |
            | left ||
            """

        let table = try firstTable(in: markdown)
        #expect(table.headers == ["", "Middle", ""])
        #expect(
            table.rows == [
                ["", "value", ""],
                ["left", "", ""]
            ])
    }

    @Test("Rejects mismatched header and delimiter counts and invalid delimiters")
    func invalidTablesStayPlainText() {
        let tooManyCols = MarkdownTableParser.maxColumns + 1
        let wideHeader = "| " + (1...tooManyCols).map { "C\($0)" }.joined(separator: " | ") + " |"
        let wideDelim =
            "| " + Array(repeating: "---", count: tooManyCols).joined(separator: " | ") + " |"
        let tooManyRows =
            "| A | B |\n| --- | --- |\n"
            + (0...MarkdownTableParser.maxRows).map { "| \($0) | x |" }.joined(separator: "\n")
        // Every line is a valid header/delimiter pair, so a rescan from each row would find a table.
        let tooManyDelimiterRows = String(
            repeating: "|-|\n", count: MarkdownTableParser.maxRows + 3)
        let cases = [
            "",
            "Plain text only",
            "Plain text with trailing newline\n",
            "Plain text with CRLF\r\n",
            "Title\n---",
            "---\ntitle: Frontmatter\n---",
            "# Heading | col\n---|---",
            "> Quote | col\n---|---",
            "| A | B |\n| --- |",
            "| A | B |\n| :--- | : |",
            "| A | B |\n| --- ||",
            "| A | B |\n| --:-- | --- |",
            "\(wideHeader)\n\(wideDelim)",
            tooManyRows,
            tooManyDelimiterRows
        ]

        for input in cases {
            let blocks = MarkdownTableParser.blocks(in: input)
            #expect(!MarkdownTableParser.containsTable(in: input), "Unexpected table in: \(input)")
            if input.isEmpty {
                #expect(blocks.isEmpty)
            } else {
                #expect(blocks == [.text(input)], "Expected verbatim text for: \(input)")
            }
        }
    }

    @Test("Ignores table syntax inside fenced or indented code blocks")
    func fencedAndIndentedCodeIgnored() throws {
        let fenced = """
            ```markdown
            | A | B |
            | --- | --- |
            | 1 | 2 |
            ```

            | Live | Table |
            | --- | --- |
            | yes | ok |
            """

        let blocks = MarkdownTableParser.blocks(in: fenced)
        try #require(blocks.count == 2)
        if case .text(let code) = blocks[0] {
            #expect(code.contains("| A | B |"))
        } else {
            Issue.record("Expected fenced code block to stay text")
        }
        if case .table(let table) = blocks[1] {
            #expect(table.headers == ["Live", "Table"])
        } else {
            Issue.record("Expected live table after closing fence")
        }

        let indented = "    | A | B |\n    | --- | --- |\n    | 1 | 2 |"
        #expect(!MarkdownTableParser.containsTable(in: indented))

        let tildeAndUnclosed = """
            ~~~markdown
            | A | B |
            | --- | --- |
            ~~~

            ````
            | C | D |
            | --- | --- |
            ```
            | E | F |
            | --- | --- |
            """
        #expect(!MarkdownTableParser.containsTable(in: tildeAndUnclosed))
    }

    @Test("Handles CRLF line endings and ends tables cleanly before plain prose")
    func crlfAndFollowingProse() {
        let markdown = "| Col 1 | Col 2 |\r\n| :--- | ---: |\r\n| v1 | 42 |\r\nFollowing prose."
        let blocks = MarkdownTableParser.blocks(in: markdown)
        #expect(
            blocks == [
                .table(
                    MarkdownTable(
                        headers: ["Col 1", "Col 2"],
                        alignments: [.left, .right],
                        rows: [["v1", "42"]]
                    )),
                .text("Following prose.")
            ])
    }

    @Test("Renders inline Markdown formatting inside cells while keeping literal paths intact")
    func inlineCellFormatting() {
        let styled = MarkdownTableParser.inlineAttributedString(
            "**Name** `cmd` *note*", style: .callout, scale: 1, isHeader: false)
        #expect(String(styled.characters) == "Name cmd note")
        let intents = styled.runs.compactMap(\.inlinePresentationIntent)
        #expect(intents.contains(.stronglyEmphasized))
        #expect(intents.contains(.code))
        #expect(intents.contains(.emphasized))

        let path = MarkdownTableParser.inlineAttributedString(
            #"C:\Users\alice"#, style: .callout, scale: 1, isHeader: false)
        #expect(String(path.characters) == #"C:\Users\alice"#)
        #expect(
            MarkdownTableParser.inlineAttributedString(
                "", style: .callout, scale: 1, isHeader: false
            ).characters.isEmpty)

        // Only http/https links remain interactive; non-web URI schemes are stripped.
        let safeWeb = MarkdownTableParser.inlineAttributedString(
            "[Docs](https://gancho.app/docs)", style: .callout, scale: 1, isHeader: false)
        #expect(safeWeb.runs.compactMap(\.link) == [URL(string: "https://gancho.app/docs")!])

        for unsafeMarkdown in [
            "[Local](file:///etc/hosts)",
            "[Run](shortcuts://run-shortcut?name=Test)",
            "[Deep](gancho://settings)"
        ] {
            let rendered = MarkdownTableParser.inlineAttributedString(
                unsafeMarkdown, style: .callout, scale: 1, isHeader: false)
            #expect(rendered.runs.compactMap(\.link).isEmpty, "stripped link in: \(unsafeMarkdown)")
        }
    }

    @Test("Normalizes mismatched header and alignment counts and enforces preview byte cap")
    func tableNormalizationAndPreviewCap() {
        let uneven = MarkdownTable(headers: ["A", "B"], alignments: [.left], rows: [])
        #expect(uneven.headers == ["A", "B"])
        #expect(uneven.alignments == [.left, .unspecified])

        let oversized =
            "| A | B |\n| --- | --- |\n| 1 | 2 |\n"
            + String(repeating: "x", count: MarkdownTableParser.maxPreviewBytes)
        #expect(!MarkdownTableParser.hasPreviewableTable(in: oversized, kind: .text))
        #expect(
            MarkdownTableParser.hasPreviewableTable(
                in: "| A | B |\n| --- | --- |\n| 1 | 2 |", kind: .text))
        #expect(
            !MarkdownTableParser.hasPreviewableTable(
                in: "| A | B |\n| --- | --- |\n| 1 | 2 |", kind: .code))
    }
}

@Suite("MarkdownTableView — render caching and width")
@MainActor
struct MarkdownTableViewCachingTests {
    @Test("Reuses derived values until their key changes")
    func memoReusesValueForSameKey() {
        let memo = ViewMemo<String, Int>()
        var computed = 0
        let compute: (String) -> Int = {
            computed += 1
            return $0.count
        }
        #expect(memo.value(for: "| a |", compute: compute) == 5)
        #expect(memo.value(for: "| a |", compute: compute) == 5)
        #expect(computed == 1)
        #expect(memo.value(for: "| ab |", compute: compute) == 6)
        #expect(computed == 2)
    }

    @Test("Ignores width changes as narrow as a legacy scroller")
    func widthIgnoresScrollerSizedChanges() {
        #expect(MarkdownPreviewView.adoptedWidth(current: 0, measured: 320) == 320)
        #expect(MarkdownPreviewView.adoptedWidth(current: 320, measured: 305) == 320)
        #expect(MarkdownPreviewView.adoptedWidth(current: 305, measured: 320) == 305)
        #expect(MarkdownPreviewView.adoptedWidth(current: 320, measured: 280) == 280)
    }
}
