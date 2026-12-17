import Foundation
import SwiftUI
import Testing

@testable import GanchoDesign

@Suite("MarkdownTableParser — GFM pipe tables")
struct MarkdownTableTests {
    private func firstTable(in markdown: String) throws -> MarkdownTable {
        let blocks = MarkdownTableParser.blocks(in: markdown)
        let first = try #require(blocks.first)
        #expect(blocks.count == 1)
        guard case .table(let table) = first else {
            Issue.record("Expected a single table block, got \(blocks)")
            return MarkdownTable(headers: [], alignments: [], rows: [])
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

    @Test("Supports single-column tables with pipes and header-only tables")
    func singleColumnAndHeaderOnly() throws {
        let singleColumn = """
            | Status |
            | :---: |
            """
        let table = try firstTable(in: singleColumn)
        #expect(table.headers == ["Status"])
        #expect(table.alignments == [.center])
        #expect(table.rows.isEmpty)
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
        let cases = [
            "",
            "Plain text only",
            "Title\n---",
            "---\ntitle: Frontmatter\n---",
            "| A | B |\n| --- |",
            "| A | B |\n| :--- | : |",
            "| A | B |\n| --- ||",
            "| A | B |\n| --:-- | --- |",
            "\(wideHeader)\n\(wideDelim)"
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
    func fencedAndIndentedCodeIgnored() {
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
        #expect(blocks.count == 2)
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
    }
}
