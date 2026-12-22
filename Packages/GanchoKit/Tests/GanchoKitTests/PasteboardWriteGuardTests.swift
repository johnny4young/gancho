import Foundation
import Testing

/// A view that writes the pasteboard itself skips secret detection, so its copy
/// could send a secret to other devices.
@Suite("Mac copies conceal secrets")
struct PasteboardWriteGuardTests {
    /// A writer named anywhere, or the general pasteboard written, stored or
    /// handed on, which would hide a later write from this search. Reading a
    /// property of it, or passing `.general` to a reader, is fine.
    private static let writes = [
        #"\bSystemPasteboardWriter\b"#,
        #"NSPasteboard\s*\.general(?!\s*\.\s*(changeCount|string|types|data|pasteboardItems)\b)"#,
        #":\s*NSPasteboard\??\s*="#,
        #"NSPasteboard\(name:\s*\.general"#
    ].joined(separator: "|")

    @Test("Only the copier, an edited image and Gancho's own commands write the pasteboard")
    func copiesGoThroughTheCopier() throws {
        let offenders = try DesignTokenGuardTests.matches(
            of: Self.writes)
        // Once each, so a second write in one of these files is found too.
        #expect(
            offenders.map { String($0.prefix { $0 != ":" }) }.sorted() == [
                "AppModel+NotchShelf.swift", "AppModel.swift", "MCPAccessView.swift",
                "NewMCPGrantView.swift"
            ], "use AppModel.copier: \(offenders)")
    }

    @Test(
        "The search sees writers and aliases, not reads",
        arguments: [
            ("SystemPasteboardWriter().write(content)", true),
            ("let writer = SystemPasteboardWriter()", true),
            ("let writer: SystemPasteboardWriter = .init()", true),
            ("NSPasteboard.general.setString(text, forType: .string)", true),
            ("NSPasteboard.general.clearContents()", true),
            ("let board = NSPasteboard.general\n", true),
            ("let board: NSPasteboard = .general", true),
            ("write(to: NSPasteboard.general)", true),
            ("NSPasteboard.general.changeCount == count", false),
            ("NSPasteboard.general.string(forType: .string)", false),
            ("NSPasteboardReader.allTypes(on: .general)", false)
        ])
    func searchPattern(source: String, isFound: Bool) throws {
        let regex = try NSRegularExpression(pattern: Self.writes)
        let range = NSRange(source.startIndex..., in: source)
        #expect((regex.firstMatch(in: source, range: range) != nil) == isFound)
    }
}
