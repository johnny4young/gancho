import Foundation
import GRDB

/// A saved filter or a recipe: one encoded definition per ID.
protocol SavedDefinition: Codable, Equatable, Sendable {
    var id: UUID { get set }
}

extension SmartCollectionRule: SavedDefinition {}
extension TextRecipe: SavedDefinition {}

extension StoreSnapshotMerge {
    struct SavedDefinitions: Sendable {
        var filters: [SmartCollectionRule] = []
        var recipes: [TextRecipe] = []

        init() {}

        /// Leaves out what the store itself could not read back, and the recipes
        /// Gancho ships: one missing here was deleted on purpose.
        init(in db: Database) throws {
            filters = try Self.fetch("SELECT definition FROM saved_filter ORDER BY rowid", in: db)
            recipes = try Self.fetch(
                "SELECT definition FROM text_recipe WHERE LENGTH(definition) <= 65536 ORDER BY rowid",
                in: db
            )
            .filter { !TextRecipePresets.all.contains($0) }
        }

        private static func fetch<Definition: SavedDefinition>(
            _ sql: String, in db: Database
        ) throws -> [Definition] {
            try Data.fetchAll(db, sql: sql)
                .compactMap { try? JSONDecoder().decode(Definition.self, from: $0) }
        }

        /// The filters, pointed at the boards the merge matched or created.
        func filters(movingBoards boardIDMap: [String: String]) -> [SmartCollectionRule] {
            filters.map { filter in
                guard let board = filter.boardID,
                    let moved = boardIDMap[board.uuidString].flatMap(UUID.init(uuidString:))
                else { return filter }
                var filter = filter
                filter.boardID = moved
                return filter
            }
        }
    }

    /// Adds the definitions this store lacks. One that differs from the store's
    /// goes beside it under an ID derived from its own, so nothing is overwritten
    /// and merging again adds no copies.
    static func add<Definition: SavedDefinition>(
        _ definitions: [Definition], to table: String, in db: Database
    ) throws -> Int {
        var added = 0
        for var definition in definitions {
            for id in restoredIDs(for: definition.id.uuidString).compactMap(UUID.init(uuidString:))
            {
                definition.id = id
                let existing = try Data.fetchOne(
                    db, sql: "SELECT definition FROM \(table) WHERE id = ?",
                    arguments: [id.uuidString])
                guard let existing else {
                    try db.execute(
                        sql: "INSERT INTO \(table) (id, definition) VALUES (?, ?)",
                        arguments: [id.uuidString, try JSONEncoder().encode(definition)])
                    added += 1
                    break
                }
                let local = try? JSONDecoder().decode(Definition.self, from: existing)
                if local == definition { break }
            }
        }
        return added
    }
}
