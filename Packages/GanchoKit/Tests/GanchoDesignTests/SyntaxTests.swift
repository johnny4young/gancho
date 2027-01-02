import SwiftUI
import Testing

@testable import GanchoDesign

/// `GanchoSyntax` is the local highlighter shared by the panel preview and the
/// Library editor. These cover each token kind and the false positives the
/// structural approach is designed to avoid (`://`, `#fff`, keyword-as-substring).
@Suite("GanchoSyntax tokenizer")
struct SyntaxTests {
    /// (substring, kind) pairs, in document order — readable assertions.
    private func classified(_ source: String) -> [(text: String, kind: GanchoSyntax.TokenKind)] {
        GanchoSyntax.tokens(in: source).map { (String(source[$0.range]), $0.kind) }
    }

    private func kinds(_ source: String) -> [GanchoSyntax.TokenKind] {
        GanchoSyntax.tokens(in: source).map(\.kind)
    }

    @Test("Highlighting tints exactly the token characters, even after grapheme clusters")
    func highlightedBridgesByCharacter() {
        let source = "👨‍👩‍👧 e\u{301} let x = 1"
        let highlighted = GanchoTokens.Syntax.highlighted(source)
        let tinted = highlighted.runs.compactMap { run in
            run.foregroundColor == nil ? nil : String(highlighted[run.range].characters)
        }
        #expect(tinted == ["let", "1"])
        #expect(String(highlighted.characters) == source)
    }

    @Test("Tonal previews tint strings, numbers, placeholders and comments; keywords stay ink")
    func tonalTints() {
        #expect(GanchoTokens.Syntax.tonalTriples(for: .keyword) == nil)
        let tinted = GanchoSyntax.TokenKind.allCases.filter { $0 != .keyword }
        let tints = tinted.compactMap { GanchoTokens.Syntax.tonalTriples(for: $0) }
        #expect(tints.count == tinted.count)
        #expect(Set(tints.map { "\($0.dark)" }).count == tints.count, "one tint per kind")
        for kind in tinted {
            let tonal = GanchoTokens.Syntax.tonalTriples(for: kind).map { "\($0)" }
            #expect(tonal != "\(GanchoTokens.Syntax.triples(for: kind))", "\(kind) left the editor")
        }
    }

    // On the main actor: the tints are AppKit dynamic colours.
    @MainActor
    @Test("A tonal preview keeps keywords in ink without bold weight")
    func tonalPreview() {
        let source = "let name = \"gancho\" // 1"
        let tonal = GanchoTokens.Syntax.tonal(source)
        #expect(String(tonal.characters) == source)
        let strong = tonal.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
        #expect(strong.isEmpty)
        let ink = GanchoTokens.Palette.ink
        let plain = tonal.runs.filter { $0.foregroundColor == ink }
        #expect(plain.map { String(tonal[$0.range].characters) }.joined().contains("let"))
        #expect(plain.map { String(tonal[$0.range].characters) }.joined().contains("name"))
        #expect(!plain.contains { String(tonal[$0.range].characters).contains("gancho") })
    }

    // MARK: Keywords

    @Test("Keywords are tinted; surrounding identifiers are not")
    func keywords() {
        let tokens = classified("func greet() { return }")
        #expect(tokens.contains { $0.text == "func" && $0.kind == .keyword })
        #expect(tokens.contains { $0.text == "return" && $0.kind == .keyword })
        #expect(!tokens.contains { $0.text == "greet" })
    }

    @Test("Suppressing placeholders leaves braces as plain text and preserves code tokens")
    func suppressPlaceholdersForLiteralSnippets() {
        let source = "import {useState} from 'react'\nfunc f() {return}"
        let withPlaceholders = GanchoSyntax.tokens(in: source)
        #expect(withPlaceholders.contains { $0.kind == .placeholder })

        let literal = GanchoSyntax.tokens(in: source, includePlaceholders: false)
        #expect(!literal.contains { $0.kind == .placeholder })
        let texts = literal.map { (String(source[$0.range]), $0.kind) }
        #expect(texts.contains { $0.0 == "import" && $0.1 == .keyword })
        #expect(texts.contains { $0.0 == "'react'" && $0.1 == .string })
        #expect(texts.contains { $0.0 == "func" && $0.1 == .keyword })
        #expect(texts.contains { $0.0 == "return" && $0.1 == .keyword })
    }

    @Test("Keyword matching is word-bounded, not substring (no false positives)")
    func keywordWordBoundary() {
        // "defunct" contains the substring "func"; "functions" contains
        // "function". A substring matcher would tint both — the tokenizer must
        // not, because each is a single identifier.
        #expect(kinds("defunct").isEmpty)
        #expect(kinds("functions").isEmpty)
    }

    @Test("SQL keywords match in their conventional uppercase form")
    func sqlKeywords() {
        let tokens = classified("SELECT id FROM clip")
        #expect(tokens.contains { $0.text == "SELECT" && $0.kind == .keyword })
        #expect(tokens.contains { $0.text == "FROM" && $0.kind == .keyword })
    }

    // MARK: Strings

    @Test("Double- and single-quoted strings are one token, escapes honoured")
    func strings() {
        #expect(
            classified(#"x = "hello world""#).contains {
                $0.text == "\"hello world\"" && $0.kind == .string
            })
        #expect(classified("c = 'a'").contains { $0.text == "'a'" && $0.kind == .string })
        // The escaped quote does not end the string early.
        #expect(classified(#""a\"b""#).contains { $0.text == #""a\"b""# && $0.kind == .string })
    }

    @Test("A number inside a string is not separately tinted")
    func numberInsideStringIsNotDoubleClassified() {
        #expect(kinds(#""42""#) == [.string])
    }

    // MARK: Comments

    @Test("// runs to end of line, but :// (a URL scheme) does not start one")
    func lineCommentsAndURLs() {
        #expect(
            classified("x = 1 // note").contains { $0.text == "// note" && $0.kind == .comment })
        #expect(!kinds("see https://example.com/path").contains(.comment))
    }

    @Test("# is a comment only as the first non-blank on its line")
    func hashComments() {
        #expect(classified("# heading").contains { $0.kind == .comment })
        #expect(classified("    # indented").contains { $0.kind == .comment })
        // Mid-line # (a CSS hex colour) is not a comment.
        #expect(!kinds("color: #fff").contains(.comment))
    }

    @Test("A keyword inside a comment is not separately tinted")
    func keywordInsideCommentIsNotDoubleClassified() {
        #expect(kinds("// func return").filter { $0 == .comment }.count == 1)
        #expect(!kinds("// func return").contains(.keyword))
    }

    // MARK: Numbers

    @Test("Integer and decimal runs are numbers; digits inside identifiers are not")
    func numbers() {
        #expect(classified("count = 42").contains { $0.text == "42" && $0.kind == .number })
        #expect(classified("pi = 3.14").contains { $0.text == "3.14" && $0.kind == .number })
        // "v2" is one identifier, not a number.
        #expect(!kinds("v2").contains(.number))
    }

    // MARK: Placeholders

    @Test("{field} is a placeholder; empty or multi-line braces are not")
    func placeholders() {
        #expect(
            classified("Hola {nombre}").contains {
                $0.text == "{nombre}" && $0.kind == .placeholder
            })
        #expect(
            classified("antes del {fecha:mañana}").contains {
                $0.text == "{fecha:mañana}" && $0.kind == .placeholder
            })
        #expect(!kinds("empty {}").contains(.placeholder))
        #expect(!kinds("{multi\nline}").contains(.placeholder))
        // Code braces contain whitespace and must not read as placeholders.
        #expect(!kinds("if x { return }").contains(.placeholder))
        #expect(!kinds("@layer base { * { margin: 0 } }").contains(.placeholder))
    }

    // MARK: Edges

    @Test("Empty input yields no tokens")
    func empty() {
        #expect(GanchoSyntax.tokens(in: "").isEmpty)
    }

    @Test("Every token's range bridges to a non-empty NSRange")
    func rangesBridge() {
        let source = "let url = \"https://x\" // {tag} 7"
        for token in GanchoSyntax.tokens(in: source) {
            #expect(!source[token.range].isEmpty)
        }
    }
}
