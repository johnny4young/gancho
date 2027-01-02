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

    @Test("Fill applies values everywhere, defaults fill the gaps, omitted fields stay literal")
    func filling() {
        let template = "Hi {name:World}, {greeting} {name:World}. Count: {n}"
        let filled = SnippetTemplate.fill(template, values: ["greeting": "hola"])
        #expect(filled == "Hi World, hola World. Count: {n}")
        let cleared = SnippetTemplate.fill(template, values: ["greeting": "hola", "n": ""])
        #expect(cleared == "Hi World, hola World. Count: ")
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

    @Test("Maccy items keep pin, typed title and copy date, and count once when unsupported")
    func maccyItems() async throws {
        let older = Date(timeIntervalSinceReferenceDate: 740_000_000)
        let newer = Date(timeIntervalSinceReferenceDate: 760_000_000)
        let dbURL = try await makeMaccyDatabase([
            .init(pin: "b", title: "Deploy", copiedAt: older, contents: [.text("git push")]),
            .init(
                title: "Hello from web", copiedAt: older,
                contents: [
                    .init("public.html", "<p>Hello from web</p>"),
                    .text("  Hello from web  "),
                    .init("public.rtf", "{\\rtf1 Hello}")
                ]),
            // Same text as the pin, copied later: the pin must still come first.
            .init(title: "git push", copiedAt: newer, contents: [.text("git push")]),
            .init(
                title: "Recognized text", copiedAt: newer,
                contents: [.init("public.tiff", "II*"), .init("public.png", "PNG")])
        ])
        defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }

        let hashBefore = try fileHash(dbURL)
        let document = try await ClipImporter.readMaccy(databaseAt: dbURL)

        #expect(try fileHash(dbURL) == hashBefore)
        #expect(document.unsupportedCount == 1)
        #expect(
            document.candidates == [
                .init(text: "git push", title: "Deploy", isPinned: true, copiedAt: older),
                .init(text: "git push", copiedAt: newer),
                .init(text: "  Hello from web  ", copiedAt: older)
            ])
    }

    @Test(
        "Maccy titles generated from the clip are not imported as custom titles",
        arguments: [
            (
                title: "Release notes", contents: [.text("v1.2.3 shipped")],
                expected: "Release notes"
            ),
            (title: "", contents: [.text("untitled")], expected: nil),
            (
                title: String(repeating: "a", count: 1_000),
                contents: [.text(String(repeating: "a", count: 1_200))], expected: nil
            ),
            // Maccy up to 2.7.0 kept one character more.
            (
                title: String(repeating: "a", count: 1_001),
                contents: [.text(String(repeating: "a", count: 1_200))], expected: nil
            ),
            (title: "··one⏎⇥two··", contents: [.text("  one\n\ttwo  ")], expected: nil),
            (title: "hello world", contents: [.text("hello\u{FFFC} world")], expected: nil),
            (
                title: "file:///tmp/report.pdf",
                contents: [
                    .init("public.file-url", "file:///tmp/report.pdf"), .text("report.pdf")
                ], expected: nil
            ),
            (
                title: "Recognized text",
                contents: [.init("public.png", "PNG"), .text("Caption")], expected: nil
            )
        ] as [(title: String, contents: [MaccyFixtureContent], expected: String?)])
    func maccyTitles(
        title: String, contents: [MaccyFixtureContent], expected: String?
    ) async throws {
        let dbURL = try await makeMaccyDatabase([.init(title: title, contents: contents)])
        defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }

        let document = try await ClipImporter.readMaccy(databaseAt: dbURL)
        #expect(document.candidates.map(\.title) == [expected])
    }

    @Test("Maccy items without readable text are unsupported")
    func maccyUnreadableText() async throws {
        let dbURL = try await makeMaccyDatabase([
            .init(contents: [.init("public.utf8-plain-text", Data([0xFF, 0xFE]))]),
            .init(contents: [.text("a\0b")]),
            .init(contents: [.text(" \n")]),
            .init(contents: []),
            .init(contents: [.text(" "), .text("second row")]),
            .init(contents: [.text("hello\0")])
        ])
        defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }

        let document = try await ClipImporter.readMaccy(databaseAt: dbURL)
        #expect(document.candidates == [.init(text: "second row"), .init(text: "hello")])
        #expect(document.unsupportedCount == 4)
    }

    @Test(
        "A Maccy item with several text rows keeps every one, and its generated title is not custom"
    )
    func maccySeveralTextRows() async throws {
        let dbURL = try await makeMaccyDatabase([
            .init(
                pin: "b", title: "second",
                contents: [.text("first"), .text("second"), .text("first")])
        ])
        defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }

        let document = try await ClipImporter.readMaccy(databaseAt: dbURL)
        #expect(
            document.candidates == [
                .init(text: "first", isPinned: true), .init(text: "second", isPinned: true)
            ])
        #expect(document.unsupportedCount == 0)
    }

    @Test("A Maccy schema missing title and date columns still imports pins")
    func maccyMissingColumns() async throws {
        let dbURL = try await makeMaccyDatabase([
            .init(pin: "b", title: "Lost", copiedAt: .now, contents: [.text("kept")])
        ])
        defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }
        try await DatabaseQueue(path: dbURL.path).write { db in
            for column in ["ZTITLE", "ZFIRSTCOPIEDAT", "ZLASTCOPIEDAT"] {
                try db.execute(sql: "ALTER TABLE ZHISTORYITEM DROP COLUMN \(column)")
            }
        }

        let document = try await ClipImporter.readMaccy(databaseAt: dbURL)
        #expect(document.candidates == [.init(text: "kept", isPinned: true)])
    }

    private func makeMaccyDatabase(_ items: [MaccyFixtureItem]) async throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maccy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbURL = dir.appendingPathComponent("Storage.sqlite")
        try await DatabaseQueue(path: dbURL.path).write { db in
            try db.execute(
                sql: """
                    CREATE TABLE ZHISTORYITEM (
                        Z_PK INTEGER PRIMARY KEY, ZFIRSTCOPIEDAT TIMESTAMP,
                        ZLASTCOPIEDAT TIMESTAMP, ZPIN VARCHAR, ZTITLE VARCHAR);
                    CREATE TABLE ZHISTORYITEMCONTENT (
                        Z_PK INTEGER PRIMARY KEY, ZITEM INTEGER, ZTYPE VARCHAR, ZVALUE BLOB);
                    """)
            for item in items {
                let copiedAt = item.copiedAt?.timeIntervalSinceReferenceDate
                try db.execute(
                    sql: """
                        INSERT INTO ZHISTORYITEM (ZFIRSTCOPIEDAT, ZLASTCOPIEDAT, ZPIN, ZTITLE)
                        VALUES (?, ?, ?, ?)
                        """,
                    arguments: [copiedAt, copiedAt, item.pin, item.title])
                let itemKey = db.lastInsertedRowID
                for content in item.contents {
                    try db.execute(
                        sql:
                            "INSERT INTO ZHISTORYITEMCONTENT (ZITEM, ZTYPE, ZVALUE) VALUES (?, ?, ?)",
                        arguments: [itemKey, content.type, content.value])
                }
            }
        }
        return dbURL
    }

    @Test("Corrupt Maccy source returns cannotOpenMaccyDatabase rather than schema mismatch")
    func corruptMaccy() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("corrupt-\(UUID().uuidString).sqlite")
        try Data("not sqlite".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        await #expect(throws: ClipImporter.ImportError.unreadable(.cannotOpenMaccyDatabase)) {
            _ = try await ClipImporter.readMaccy(databaseAt: url)
        }

        // The schema, on the first page, still reads; the rows don't.
        let damaged = try await makeMaccyDatabase(
            [MaccyFixtureItem(contents: [.text("hello")])])
        defer { try? FileManager.default.removeItem(at: damaged.deletingLastPathComponent()) }
        var bytes = try Data(contentsOf: damaged)
        bytes.replaceSubrange(4_096..., with: Data(repeating: 0xFF, count: bytes.count - 4_096))
        try bytes.write(to: damaged)
        await #expect(throws: ClipImporter.ImportError.unreadable(.cannotOpenMaccyDatabase)) {
            _ = try await ClipImporter.readMaccy(databaseAt: damaged)
        }
    }

    @Test("A locked Maccy database is waited for, then reported as one that can't be opened")
    func lockedMaccy() async throws {
        let dbURL = try await makeMaccyDatabase(
            [MaccyFixtureItem(contents: [.text("hello")])])
        defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }
        // Keeps the lock between calls, so no thread has to block on it.
        var configuration = Configuration()
        configuration.allowsUnsafeTransactions = true
        let maccy = try DatabaseQueue(path: dbURL.path, configuration: configuration)
        try await maccy.writeWithoutTransaction { try $0.execute(sql: "BEGIN EXCLUSIVE") }

        await #expect(throws: ClipImporter.ImportError.unreadable(.cannotOpenMaccyDatabase)) {
            _ = try await ClipImporter.readMaccy(databaseAt: dbURL, busyTimeout: 0.05)
        }

        // A thread of its own: a global queue waits while busy tests hold every core.
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 0.1)
            try? maccy.writeWithoutTransaction { try $0.execute(sql: "ROLLBACK") }
        }
        let document = try await ClipImporter.readMaccy(databaseAt: dbURL, busyTimeout: 30)
        #expect(document.candidates.map(\.text) == ["hello"])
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

struct MaccyFixtureItem: Sendable {
    var pin: String?
    var title = ""
    var copiedAt: Date?
    var contents: [MaccyFixtureContent]
}

struct MaccyFixtureContent: Sendable {
    let type: String
    let value: Data

    init(_ type: String, _ value: Data) {
        self.type = type
        self.value = value
    }

    init(_ type: String, _ value: String) {
        self.init(type, Data(value.utf8))
    }

    static func text(_ value: String) -> Self {
        .init("public.utf8-plain-text", value)
    }
}
