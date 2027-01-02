import Foundation
import GRDB
import Testing

@_spi(GanchoInternal) @testable import GanchoKit

@Suite("Mid-word matches in fuzzy search")
struct ClipSubstringSearchTests {
    private func makeStore() throws -> GRDBClipboardStore {
        let store = GRDBClipboardStore(
            writer: try DatabaseQueue(),
            blobs: BlobStore(
                directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("substring-search-\(UUID().uuidString)")))
        try store.migrate()
        return store
    }

    /// `age` is in seconds before a fixed instant, so a smaller one is newer.
    @discardableResult
    private func insert(
        _ text: String, into store: GRDBClipboardStore, title: String = "",
        preview: String? = nil, age: TimeInterval = 0, kind: ClipContentKind = .text,
        isSensitive: Bool = false, expiresAt: Date? = nil
    ) async throws -> UUID {
        let item = ClipItem(
            createdAt: Date(timeIntervalSince1970: 1_700_000_000 - age), kind: kind, title: title,
            preview: preview ?? text, contentHash: UUID().uuidString, isSensitive: isSensitive,
            expiresAt: expiresAt)
        return try await store.insert(item, content: .text(text)).id
    }

    private func ids(
        _ query: ClipSearchQuery, in store: GRDBClipboardStore, limit: Int = 10
    )
        async throws -> [UUID]
    {
        try await store.search(query, limit: limit).map(\.id)
    }

    @Test(
        "Fuzzy finds text inside a word, whatever its case or accents",
        arguments: [
            ("state", "useState(false)"),
            ("token", "userAccessToken"),
            ("empresa", "api.miempresa.com"),
            ("900123456", "NIT900123456"),
            ("渋谷", "東京都渋谷区道玄坂"),
            ("渋", "東京都渋谷区道玄坂"),
            ("funcion", "miFunción"),
            ("FUNCIÓN", "mifuncion")
        ])
    func findsTextInsideWords(query: String, body: String) async throws {
        let store = try makeStore()
        let clip = try await insert(body, into: store)
        #expect(try await ids(ClipSearchQuery(text: query), in: store) == [clip])
        #expect(try await ids(ClipSearchQuery(text: query, mode: .exact), in: store).isEmpty)
    }

    @Test("Word matches keep their order; mid-word ones follow, newest first, up to the limit")
    func wordMatchesStayFirst() async throws {
        let store = try makeStore()
        let oldest = try await insert("getState()", into: store, age: 30)
        try await insert("state machine, with a longer text", into: store, age: 50)
        try await insert("state useState", into: store, age: 40)
        let newest = try await insert("useState(1)", into: store, age: 10)
        let middle = try await insert("useState(2)", into: store, age: 20)
        let words = try await ids(ClipSearchQuery(text: "state", wordMatching: .starts), in: store)
        #expect(words.count == 2)
        #expect(
            try await ids(ClipSearchQuery(text: "state", wordMatching: .inside), in: store)
                == [newest, middle, oldest])

        let query = ClipSearchQuery(text: "state")
        #expect(try await ids(query, in: store) == words + [newest, middle, oldest])
        #expect(try await ids(query, in: store, limit: 4) == words + [newest, middle])
        #expect(try await ids(query, in: store, limit: 2) == words)
        #expect(try await ids(query, in: store, limit: 0).isEmpty)
    }

    @Test("Every token must match, in any field the query allows")
    func tokensAndFields() async throws {
        let store = try makeStore()
        let clip = try await insert(
            "userAccessToken", into: store, title: "miCafe", preview: "summary")
        try await insert("refreshToken", into: store)

        #expect(try await ids(ClipSearchQuery(text: "afe token"), in: store) == [clip])
        #expect(
            try await ids(ClipSearchQuery(text: "ccess", metadataOnly: true), in: store).isEmpty)
        #expect(
            try await ids(ClipSearchQuery(text: "afe", metadataOnly: true), in: store) == [clip])
        #expect(try await ids(ClipSearchQuery(text: "ccess", bodyOnly: true), in: store) == [clip])
        #expect(try await ids(ClipSearchQuery(text: "afe", bodyOnly: true), in: store).isEmpty)
    }

    @Test("Wildcards are literal, and input found in almost every clip adds nothing")
    func literalAndUnselectiveInput() async throws {
        let store = try makeStore()
        let underscore = try await insert("foo_bar", into: store)
        let percent = try await insert("x100%y", into: store)
        try await insert("fooxbar 100 - y", into: store)

        #expect(try await ids(ClipSearchQuery(text: "oo_ba"), in: store) == [underscore])
        #expect(try await ids(ClipSearchQuery(text: "00%y"), in: store) == [percent])
        for text in ["o", "é", "%", "_", "a r", String(repeating: "oo ", count: 400)] {
            #expect(try await ids(ClipSearchQuery(text: text), in: store).isEmpty, "\(text)")
        }
        for mode in ClipSearchQuery.Mode.allCases {
            let query = ClipSearchQuery(
                text: mode == .fuzzy ? "" : "foo", mode: mode, wordMatching: .inside)
            #expect(try await ids(query, in: store).isEmpty, "\(mode) has no mid-word group")
        }
    }

    @Test("Protected, expired and archived clips stay out of mid-word matches")
    func protectedClipsStayOut() async throws {
        let store = try makeStore()
        try await insert("myFlaggedToken", into: store, isSensitive: true)
        for kind in Set(ClipContentKind.allCases).subtracting(ClipContentKind.unmaskedKinds) {
            try await insert("my\(kind.rawValue)Token", into: store, kind: kind)
            let onlyProtected = ClipSearchQuery(text: "token", kinds: [kind])
            #expect(try await ids(onlyProtected, in: store).isEmpty)
        }
        try await insert("myExpiredToken", into: store, expiresAt: .now.addingTimeInterval(-60))
        let archived = try await insert("myArchivedToken", into: store)
        try await store.writer.write { db in
            try db.execute(
                sql: "UPDATE clip SET isArchived = 1 WHERE id = ?", arguments: [archived.uuidString]
            )
        }
        #expect(try await ids(ClipSearchQuery(text: "token"), in: store).isEmpty)

        let visible = try await insert("myPlainToken", into: store)
        #expect(try await ids(ClipSearchQuery(text: "token"), in: store) == [visible])
    }

    @Test("Board and explicit-id limits hold for mid-word matches")
    func grantFiltersHold() async throws {
        let store = try makeStore()
        let board = try await store.createPinboard(name: "Work")
        let granted = try await insert("userAccessToken", into: store)
        try await insert("refreshToken", into: store)
        try await store.assign(clipID: granted, toBoard: board.id)

        for query in [
            ClipSearchQuery(text: "token", boardID: board.id),
            ClipSearchQuery(text: "token", markedOnly: true),
            ClipSearchQuery(text: "token", includedIDs: [granted])
        ] {
            #expect(try await ids(query, in: store) == [granted])
        }
        #expect(try await ids(ClipSearchQuery(text: "token", includedIDs: []), in: store).isEmpty)
        #expect(try await ids(KeyboardClips.query(text: "token"), in: store).isEmpty)
    }

    @Test("A scan stops at its row ceiling and at its text budget; filters extend the reach")
    func readingIsBounded() async throws {
        let store = try makeStore()
        let old = try await insert("legacyUseState()", into: store, age: 100_000, kind: .code)
        let huge = String(repeating: "x ", count: GRDBClipboardStore.substringHaystackLimit / 2)
        let rows = GRDBClipboardStore.substringScanByteBudget / huge.utf8.count
        for index in 0..<rows {
            try await insert(huge + "\(index)", into: store, preview: "huge", age: 50_000)
        }
        let code = ClipSearchQuery(text: "state", kinds: [.code])
        #expect(try await ids(ClipSearchQuery(text: "state"), in: store).isEmpty)
        #expect(try await ids(code, in: store) == [old])

        try await store.writer.write { db in
            try db.execute(sql: "DELETE FROM clip WHERE preview = 'huge'")
        }
        #expect(try await ids(ClipSearchQuery(text: "state"), in: store) == [old])
        try await insertFillers(GRDBClipboardStore.substringScanCeiling, into: store)
        #expect(try await ids(ClipSearchQuery(text: "state"), in: store).isEmpty)
        #expect(try await ids(code, in: store) == [old])
    }

    @Test("A narrow filter looks no further back than the newest clips of the history")
    func filteredScanIsBounded() async throws {
        let store = try makeStore()
        let old = try await insert("legacyUseState()", into: store, age: 100_000, kind: .code)
        let code = ClipSearchQuery(text: "state", kinds: [.code])
        try await insertFillers(GRDBClipboardStore.substringRecentLimit - 1, into: store)
        #expect(try await ids(code, in: store) == [old])
        try await insertFillers(1, into: store)
        #expect(try await ids(code, in: store).isEmpty)
    }

    private func insertFillers(_ count: Int, into store: GRDBClipboardStore) async throws {
        try await store.importBatch(
            (0..<count).map { _ in
                let text = UUID().uuidString
                return (ClipItem(preview: text, contentHash: text), .text(text))
            })
    }
}
