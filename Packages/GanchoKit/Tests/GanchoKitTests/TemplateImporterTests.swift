import CryptoKit
import Foundation
import GRDB
import Testing

@_spi(GanchoInternal) @testable import GanchoKit

@Suite("Snippet templates")
struct SnippetTemplateTests {
    @Test("Fields parse with defaults, dedupe, and order")
    func fieldParsing() {
        let fields = SnippetTemplate.fields(
            in: "Hi {name:World}, your {thing} is ready. Bye {name:World}!")
        #expect(fields.map(\.name) == ["name", "thing"])
        #expect(fields[0].defaultValue == "World")
        #expect(fields[1].defaultValue == nil)
        #expect(SnippetTemplate.isTemplate("plain text") == false)
    }

    @Test("Fill applies values everywhere, defaults fill the gaps")
    func filling() {
        let template = "Hi {name:World}, {greeting} {name:World}. Count: {n}"
        let filled = SnippetTemplate.fill(template, values: ["greeting": "hola"])
        #expect(filled == "Hi World, hola World. Count: ")
        let full = SnippetTemplate.fill(
            template, values: ["name": "Ana", "greeting": "q", "n": "3"])
        #expect(full == "Hi Ana, q Ana. Count: 3")
    }
}

@Suite("Importers")
struct ClipImporterTests {
    @Test("CSV preview decodes quotes/newlines and reports unsupported rows")
    func csv() throws {
        let csv = """
            text,title,pinned
            "hello, world",Greeting,true
            "multi
            line",,false
            ,Missing,false
            """
        let document = try ClipImporter.readCSV(Data(csv.utf8))
        #expect(document.candidates.count == 2)
        #expect(document.unsupportedCount == 1)
        #expect(
            document.candidates[0] == .init(text: "hello, world", title: "Greeting", isPinned: true)
        )
        #expect(document.candidates[1].text == "multi\nline")
    }

    @Test("Bad CSV throws a typed error")
    func badCSV() {
        #expect(throws: ClipImporter.ImportError.unreadable(.missingTextColumn)) {
            _ = try ClipImporter.readCSV(Data("nope,really\n1,2".utf8))
        }
        #expect(throws: ClipImporter.ImportError.unreadable(.unclosedQuotedField)) {
            _ = try ClipImporter.readCSV(Data("text\n\"unfinished".utf8))
        }
    }

    @Test("Maccy preview is read-only and counts unsupported representations")
    func maccy() async throws {
        // Synthesize Maccy's Core Data shape.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maccy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("Storage.sqlite")
        let source = try DatabaseQueue(path: dbURL.path)
        try await source.write { db in
            try db.execute(
                sql: "CREATE TABLE ZHISTORYITEMCONTENT (ZTYPE TEXT, ZVALUE BLOB)")
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES ('public.utf8-plain-text', ?)",
                arguments: [Data("from maccy".utf8)])
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES ('public.tiff', ?)",
                arguments: [Data([1, 2])])
        }

        let hashBefore = try fileHash(dbURL)
        let document = try await ClipImporter.readMaccy(databaseAt: dbURL)
        let hashAfter = try fileHash(dbURL)
        #expect(document.candidates == [.init(text: "from maccy")])
        #expect(document.unsupportedCount == 1)
        #expect(hashAfter == hashBefore)
    }

    @Test("Maccy two-table schema imports pins, custom titles, copy dates, and item-level counts")
    func maccyTwoTableFixture() async throws {
        let pinnedDate = Date(timeIntervalSinceReferenceDate: 760_000_000)
        let webDate = Date(timeIntervalSinceReferenceDate: 750_000_000)
        let imageDate = Date(timeIntervalSinceReferenceDate: 740_000_000)

        let dbURL = try await makeMaccyDB(prefix: "maccy-two-table") { db in
            try Self.createStandardMaccyTables(in: db)
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEM VALUES (1, 'b', 'Deploy script', ?, ?)",
                arguments: [
                    pinnedDate.timeIntervalSinceReferenceDate,
                    pinnedDate.timeIntervalSinceReferenceDate
                ])
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (1, 1, 'public.utf8-plain-text', ?)",
                arguments: [Data("git push origin main".utf8)])
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEM VALUES (2, NULL, 'Hello from web', ?, ?)",
                arguments: [
                    webDate.timeIntervalSinceReferenceDate, webDate.timeIntervalSinceReferenceDate
                ])
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (2, 2, 'public.utf8-plain-text', ?)",
                arguments: [Data("  Hello from web  ".utf8)])
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (3, 2, 'public.html', ?)",
                arguments: [Data("<p>Hello from web</p>".utf8)])
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (4, 2, 'public.rtf', ?)",
                arguments: [Data("{\\rtf1 Hello}".utf8)])
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEM VALUES (3, NULL, 'Screenshot OCR', ?, ?)",
                arguments: [
                    imageDate.timeIntervalSinceReferenceDate,
                    imageDate.timeIntervalSinceReferenceDate
                ])
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (5, 3, 'public.tiff', ?)",
                arguments: [Data([0x49, 0x49, 0x2A, 0x00])])
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (6, 3, 'public.png', ?)",
                arguments: [Data([0x89, 0x50, 0x4E, 0x47])])
        }
        defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }

        let hashBefore = try fileHash(dbURL)
        let document = try await ClipImporter.readMaccy(databaseAt: dbURL)
        let hashAfter = try fileHash(dbURL)

        #expect(hashAfter == hashBefore)
        #expect(document.unsupportedCount == 1)
        #expect(
            document.candidates == [
                .init(
                    text: "git push origin main", title: "Deploy script",
                    isPinned: true, copiedAt: pinnedDate),
                .init(
                    text: "  Hello from web  ", title: nil,
                    isPinned: false, copiedAt: webDate)
            ])
    }

    @Test(
        "Maccy filters auto-generated titles from file URLs, OCR, truncation, and special symbols")
    func maccyAutoGeneratedTitles() async throws {
        let longText = String(repeating: "a", count: 1_200)
        let shortenedTitle = String(longText.prefix(1_000))
        let dbURL = try await makeMaccyDB(prefix: "maccy-titles") { db in
            try db.execute(
                sql: "CREATE TABLE ZHISTORYITEM (Z_PK INTEGER PRIMARY KEY, ZPIN TEXT, ZTITLE TEXT)")
            try Self.createMaccyContentTable(in: db)
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEM VALUES (1, NULL, 'file:///Users/a/report.pdf')")
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (1, 1, 'public.file-url', ?)",
                arguments: [Data("file:///Users/a/report.pdf".utf8)])
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (2, 1, 'public.utf8-plain-text', ?)",
                arguments: [Data("report.pdf".utf8)])
            try db.execute(sql: "INSERT INTO ZHISTORYITEM VALUES (2, NULL, 'Recognized OCR')")
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (3, 2, 'public.png', ?)",
                arguments: [Data(repeating: 0xFF, count: 64)])
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (4, 2, 'public.utf8-plain-text', ?)",
                arguments: [Data("Image caption".utf8)])
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEM VALUES (3, NULL, ?)", arguments: [shortenedTitle])
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (5, 3, 'public.utf8-plain-text', ?)",
                arguments: [Data(longText.utf8)])
            try db.execute(sql: "INSERT INTO ZHISTORYITEM VALUES (4, NULL, '··line1⏎⇥line2··')")
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (6, 4, 'public.utf8-plain-text', ?)",
                arguments: [Data("  line1\n\tline2  ".utf8)])
            try db.execute(sql: "INSERT INTO ZHISTORYITEM VALUES (5, NULL, 'hello world')")
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (7, 5, 'public.utf8-plain-text', ?)",
                arguments: [Data("hello\u{FFFC} world".utf8)])
            try db.execute(sql: "INSERT INTO ZHISTORYITEM VALUES (6, NULL, 'Release notes')")
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (8, 6, 'public.utf8-plain-text', ?)",
                arguments: [Data("v1.2.3 shipped".utf8)])
        }
        defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }

        let document = try await ClipImporter.readMaccy(databaseAt: dbURL)
        #expect(document.unsupportedCount == 0)
        #expect(document.candidates.map(\.title) == ["Release notes", nil, nil, nil, nil, nil])
    }

    @Test("Maccy handles pin variants, duplicate text rows, invalid BLOBs, and empty text items")
    func maccyPinAndContentEdgeCases() async throws {
        let validDate = Date(timeIntervalSinceReferenceDate: 760_000_000)
        let tooOld = Date(timeIntervalSince1970: 100).timeIntervalSinceReferenceDate
        let future = Date.now.addingTimeInterval(86_400 * 30).timeIntervalSinceReferenceDate
        let dbURL = try await makeMaccyDB(prefix: "maccy-edges") { db in
            try Self.createStandardMaccyTables(in: db, pinColumnType: "")
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEM VALUES (1, '', NULL, ?, ?)",
                arguments: [validDate.timeIntervalSinceReferenceDate, future])
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (1, 1, 'public.utf8-plain-text', ?)",
                arguments: [Data("empty pin".utf8)])
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEM VALUES (2, 1, NULL, NULL, ?)",
                arguments: [validDate.timeIntervalSinceReferenceDate])
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (2, 2, 'public.utf8-plain-text', ?)",
                arguments: [Data("   \n ".utf8)])
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (3, 2, 'public.utf8-plain-text', ?)",
                arguments: [Data("first valid".utf8)])
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (4, 2, 'public.utf8-plain-text', ?)",
                arguments: [Data("second ignored".utf8)])
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEM VALUES (3, 0, NULL, NULL, ?)", arguments: [tooOld])
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (5, 3, 'public.utf8-plain-text', ?)",
                arguments: [Data("zero pin".utf8)])
            try db.execute(sql: "INSERT INTO ZHISTORYITEM VALUES (4, NULL, NULL, NULL, NULL)")
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (6, 4, 'public.utf8-plain-text', ?)",
                arguments: [Data([0xFF, 0xFE, 0xFD])])
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (7, 4, 'public.utf8-plain-text', ?)",
                arguments: [Data([0x61, 0x00, 0x62])])
            try db.execute(sql: "INSERT INTO ZHISTORYITEM VALUES (5, NULL, NULL, NULL, NULL)")
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (8, 5, 'public.utf8-plain-text', ?)",
                arguments: [Data("   \t\n".utf8)])
        }
        defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }

        let document = try await ClipImporter.readMaccy(databaseAt: dbURL)
        #expect(document.unsupportedCount == 2)
        #expect(document.candidates.count == 3)
        let byText = Dictionary(uniqueKeysWithValues: document.candidates.map { ($0.text, $0) })
        #expect(byText["empty pin"]?.isPinned == false)
        #expect(byText["empty pin"]?.copiedAt == validDate)
        #expect(byText["first valid"]?.isPinned == true)
        #expect(byText["zero pin"]?.isPinned == false)
        #expect(byText["zero pin"]?.copiedAt == nil)
    }

    @Test("Maccy handles partial ZHISTORYITEM schemas missing optional date columns")
    func maccyPartialSchemas() async throws {
        let date = Date(timeIntervalSinceReferenceDate: 755_000_000)
        let missingFirstURL = try await makeMaccyDB(prefix: "maccy-missing-first") { db in
            try db.execute(
                sql:
                    "CREATE TABLE ZHISTORYITEM (Z_PK INTEGER PRIMARY KEY, ZPIN TEXT, ZLASTCOPIEDAT REAL)"
            )
            try db.execute(
                sql: "CREATE TABLE ZHISTORYITEMCONTENT (ZITEM INTEGER, ZTYPE TEXT, ZVALUE BLOB)")
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEM VALUES (1, 'a', ?)",
                arguments: [date.timeIntervalSinceReferenceDate])
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (1, 'public.utf8-plain-text', ?)",
                arguments: [Data("only last".utf8)])
        }
        defer {
            try? FileManager.default.removeItem(at: missingFirstURL.deletingLastPathComponent())
        }
        let docA = try await ClipImporter.readMaccy(databaseAt: missingFirstURL)
        #expect(
            docA.candidates == [
                .init(text: "only last", title: nil, isPinned: true, copiedAt: date)
            ])
        #expect(docA.unsupportedCount == 0)

        let noDatesURL = try await makeMaccyDB(prefix: "maccy-no-dates") { db in
            try db.execute(
                sql: "CREATE TABLE ZHISTORYITEM (Z_PK INTEGER PRIMARY KEY, ZPIN TEXT, ZTITLE TEXT)")
            try Self.createMaccyContentTable(in: db)
            try db.execute(sql: "INSERT INTO ZHISTORYITEM VALUES (1, 'k', 'Custom')")
            try db.execute(
                sql: "INSERT INTO ZHISTORYITEMCONTENT VALUES (1, 1, 'public.utf8-plain-text', ?)",
                arguments: [Data("no dates".utf8)])
        }
        defer { try? FileManager.default.removeItem(at: noDatesURL.deletingLastPathComponent()) }
        let docB = try await ClipImporter.readMaccy(databaseAt: noDatesURL)
        #expect(
            docB.candidates == [
                .init(text: "no dates", title: "Custom", isPinned: true, copiedAt: nil)
            ])
        #expect(docB.unsupportedCount == 0)
    }

    private func makeMaccyDB(
        prefix: String,
        populate: @Sendable @escaping (Database) throws -> Void
    ) async throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbURL = dir.appendingPathComponent("Storage.sqlite")
        let source = try DatabaseQueue(path: dbURL.path)
        try await source.write(populate)
        return dbURL
    }

    private static func createStandardMaccyTables(
        in db: Database,
        pinColumnType: String = " TEXT"
    ) throws {
        try db.execute(
            sql: """
                CREATE TABLE ZHISTORYITEM (
                    Z_PK INTEGER PRIMARY KEY,
                    ZPIN\(pinColumnType),
                    ZTITLE TEXT,
                    ZFIRSTCOPIEDAT REAL,
                    ZLASTCOPIEDAT REAL
                )
                """)
        try createMaccyContentTable(in: db)
    }

    private static func createMaccyContentTable(in db: Database) throws {
        try db.execute(
            sql: """
                CREATE TABLE ZHISTORYITEMCONTENT (
                    Z_PK INTEGER PRIMARY KEY,
                    ZITEM INTEGER,
                    ZTYPE TEXT,
                    ZVALUE BLOB
                )
                """)
    }

    @Test("Corrupt Maccy source returns a stable content-free reason")
    func corruptMaccy() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("corrupt-\(UUID().uuidString).sqlite")
        try Data("not sqlite".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        await #expect(throws: ClipImporter.ImportError.self) {
            _ = try await ClipImporter.readMaccy(databaseAt: url)
        }
    }

    @Test("Cancelling a Maccy preview preserves task cancellation")
    func cancelledMaccy() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cancelled-\(UUID().uuidString).sqlite")
        let source = try DatabaseQueue(path: url.path)
        try await source.write { database in
            try database.execute(
                sql: "CREATE TABLE ZHISTORYITEMCONTENT (ZTYPE TEXT, ZVALUE BLOB)")
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let gate = ImportCancellationGate()
        let task = Task {
            await gate.wait()
            return try await ClipImporter.readMaccy(databaseAt: url)
        }
        await gate.waitUntilBlocked()
        task.cancel()
        await gate.open()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
    }

    private func fileHash(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

private actor ImportCancellationGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var blockedContinuation: CheckedContinuation<Void, Never>?

    func wait() async {
        blockedContinuation?.resume()
        blockedContinuation = nil
        await withCheckedContinuation { continuation = $0 }
    }

    func waitUntilBlocked() async {
        guard continuation == nil else { return }
        await withCheckedContinuation { blockedContinuation = $0 }
    }

    func open() {
        continuation?.resume()
        continuation = nil
    }
}
