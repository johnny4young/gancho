import Foundation
import GRDB

/// Centralizes SQLCipher format pinning and major-version verification so every
/// encrypted connection opens with the expected SQLCipher 4 parameters and fails
/// safely before touching or archiving data if the linked codec major changes.
public enum SQLCipherKeying: Sendable {
    /// The SQLCipher format generation Gancho databases currently use.
    /// Adopting SQLCipher 5 requires an explicit `sqlcipher_export` migration,
    /// never a silent format bump.
    public static let expectedMajorVersion = 4

    public enum Failure: Error, Sendable, Equatable {
        /// `PRAGMA cipher_version` returned nil, empty, or an unparseable string.
        case missingCipherVersion
        /// Linked SQLCipher major version does not match the pinned format.
        case unsupportedMajorVersion(found: String, expectedMajor: Int)
    }

    /// Parses the leading decimal major version from a `PRAGMA cipher_version`
    /// string (for example `"4.19.0 community"` → `4`, `"5.0.0-rc"` → `5`).
    public static func majorVersion(from cipherVersion: String?) -> Int? {
        guard let raw = cipherVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty
        else { return nil }
        let prefix = raw.prefix { $0.isASCII && $0.isNumber }
        guard !prefix.isEmpty else { return nil }
        return Int(prefix)
    }

    /// Verifies that `cipherVersion` reports the expected SQLCipher major.
    public static func validateCipherVersion(
        _ cipherVersion: String?,
        expectedMajor: Int = expectedMajorVersion
    ) throws {
        guard let raw = cipherVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty,
            let major = majorVersion(from: raw)
        else {
            throw Failure.missingCipherVersion
        }
        guard major == expectedMajor else {
            throw Failure.unsupportedMajorVersion(found: raw, expectedMajor: expectedMajor)
        }
    }

    #if SQLITE_HAS_CODEC
        /// Verifies the linked SQLCipher major version on an in-memory
        /// connection before any directory, lease, or database file is touched.
        static func verifyLinkedCipherVersion(
            expectedMajor: Int = expectedMajorVersion
        ) throws {
            let probe = try DatabaseQueue()
            let version = try probe.read { db in
                try String.fetchOne(db, sql: "PRAGMA cipher_version")
            }
            try validateCipherVersion(version, expectedMajor: expectedMajor)
        }

        /// Validates the linked SQLCipher major version, applies `key`, and pins
        /// `PRAGMA cipher_compatibility` to the expected format before any page
        /// I/O runs.
        static func configure(
            _ db: Database,
            key: String,
            expectedMajor: Int = expectedMajorVersion
        ) throws {
            let version = try String.fetchOne(db, sql: "PRAGMA cipher_version")
            try validateCipherVersion(version, expectedMajor: expectedMajor)
            try db.usePassphrase(key)
            try db.execute(sql: "PRAGMA cipher_compatibility = \(expectedMajor)")
        }

        /// Pins the attached destination database's SQLCipher format before
        /// `sqlcipher_export`. Callers validate the linked major version before
        /// `ATTACH DATABASE`; this repeats the check as a backstop.
        static func configureAttachedExport(
            _ db: Database,
            alias: String,
            expectedMajor: Int = expectedMajorVersion
        ) throws {
            let version = try String.fetchOne(db, sql: "PRAGMA cipher_version")
            try validateCipherVersion(version, expectedMajor: expectedMajor)
            try db.execute(sql: "PRAGMA \(alias).cipher_compatibility = \(expectedMajor)")
        }
    #endif
}

/// Storage hygiene for every store pool, encrypted or plaintext.
enum SQLiteHygiene {
    /// Overwrites freed content with zeros. SQLCipher already forces this on
    /// keyed databases; plaintext ones need it asked for.
    static func configure(_ db: Database) throws {
        try db.execute(sql: "PRAGMA secure_delete = ON")
    }

    /// About where merging a 100k-clip index gets cheaper than scrubbing row by row,
    /// for clips of a few words. Smaller indexes and longer clips cross over sooner.
    static let bulkDeletionThreshold = 250

    /// Deletes the clips matching `predicate` and returns how many. FTS5
    /// `secure-delete` pays per indexed term, so a large batch merges the index once
    /// instead, which drops the deleted terms in this transaction too. That cost
    /// follows the size of the surviving index, not of the batch.
    static func deleteClips(
        where predicate: String, arguments: StatementArguments = [], in db: Database
    ) throws -> Int {
        let matching =
            try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM clip WHERE " + predicate, arguments: arguments) ?? 0
        let isBulk = matching >= bulkDeletionThreshold
        var deleted = 0
        try db.inSavepoint {
            if isBulk { try setFTSSecureDelete(false, in: db) }
            try db.execute(sql: "DELETE FROM clip WHERE " + predicate, arguments: arguments)
            deleted = db.changesCount
            if isBulk {
                try db.execute(sql: "INSERT INTO clip_fts(clip_fts) VALUES('optimize')")
                try setFTSSecureDelete(true, in: db)
            }
            return .commit
        }
        return deleted
    }

    static func setFTSSecureDelete(_ enabled: Bool, in db: Database) throws {
        try db.execute(
            sql: "INSERT INTO clip_fts(clip_fts, rank) VALUES('secure-delete', ?)",
            arguments: [enabled ? 1 : 0])
    }
}

extension GRDBClipboardStore {
    /// True only when an open error proves the key cannot decrypt the file.
    /// Transient I/O errors, corruption, and codec-major mismatches return
    /// false so they never trigger destructive archive recovery.
    static func isDecryptionFailure(_ error: Error) -> Bool {
        classifyOpenFailure(error) == .wrongKey
    }

    enum OpenFailureKind: Equatable, Sendable {
        case wrongKey
        case firstPageCorrupt
        case unsupportedCipherVersion
        case other
    }

    /// GRDB's `Database.validateFormat()` probes the first page with this exact
    /// statement right after `prepareDatabase`.
    static let formatValidationSQL = "SELECT * FROM sqlite_master LIMIT 1"

    /// Classifies an encrypted store open error so a first-page `SQLITE_CORRUPT`
    /// error is distinguished from mid-database corruption while never
    /// triggering automatic archive recovery.
    static func classifyOpenFailure(_ error: Error) -> OpenFailureKind {
        if error is SQLCipherKeying.Failure {
            return .unsupportedCipherVersion
        }
        guard let dbError = error as? DatabaseError else { return .other }
        if dbError.resultCode == .SQLITE_NOTADB {
            return .wrongKey
        }
        if dbError.resultCode == .SQLITE_CORRUPT, dbError.sql == formatValidationSQL {
            return .firstPageCorrupt
        }
        return .other
    }
}
