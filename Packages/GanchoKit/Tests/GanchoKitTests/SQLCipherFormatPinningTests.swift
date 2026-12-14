import Foundation
import GRDB
import Testing

@testable import GanchoKit

#if SQLITE_HAS_CODEC

    private func pinningTestKey() throws -> String { try KeychainPassphraseStore.generateKey() }

    private func pinningTempDir() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-pin-\(UUID().uuidString)", isDirectory: true)
    }

    @Suite("SQLCipher 4 format pinning")
    struct SQLCipherFormatPinningTests {
        private static let needle = "GANCHO-SQLCIPHER-PIN-NEEDLE"

        @Test("SQLCipherKeying validates expected major versions and rejects others")
        func cipherVersionValidation() throws {
            #expect(SQLCipherKeying.majorVersion(from: "4.19.0 community") == 4)
            #expect(SQLCipherKeying.majorVersion(from: "5.0.0-rc") == 5)
            #expect(SQLCipherKeying.majorVersion(from: nil) == nil)
            #expect(SQLCipherKeying.majorVersion(from: "   ") == nil)
            #expect(SQLCipherKeying.majorVersion(from: "v4") == nil)

            try SQLCipherKeying.validateCipherVersion("4.19.0 community", expectedMajor: 4)

            #expect(throws: SQLCipherKeying.Failure.missingCipherVersion) {
                try SQLCipherKeying.validateCipherVersion(nil)
            }
            #expect(throws: SQLCipherKeying.Failure.missingCipherVersion) {
                try SQLCipherKeying.validateCipherVersion("")
            }
            #expect(
                throws: SQLCipherKeying.Failure.unsupportedMajorVersion(
                    found: "5.0.0-rc", expectedMajor: 4)
            ) {
                try SQLCipherKeying.validateCipherVersion("5.0.0-rc", expectedMajor: 4)
            }
        }

        @Test("Unexpected cipher_version major aborts open without archiving even with a fresh key")
        func unexpectedCipherMajorNeverArchivesStore() async throws {
            let dir = pinningTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }

            let key = try pinningTestKey()
            var seeded: GRDBClipboardStore? = try GRDBClipboardStore(
                directory: dir, passphrase: key)
            let item = ClipItem(
                kind: .text, preview: "preserve",
                contentHash: ClipItem.hash(of: Self.needle, kind: .text))
            try await seeded?.insert(item, content: .text(Self.needle))
            seeded = nil

            do {
                _ = try GRDBClipboardStore.openEncrypted(
                    directory: dir, key: try pinningTestKey(), keyIsFresh: true,
                    expectedCipherMajor: 5)
                Issue.record("expected unsupportedMajorVersion failure")
            } catch let error as SQLCipherKeying.Failure {
                if case .unsupportedMajorVersion(let found, let expectedMajor) = error {
                    #expect(SQLCipherKeying.majorVersion(from: found) == 4)
                    #expect(expectedMajor == 5)
                } else {
                    Issue.record("unexpected SQLCipherKeying.Failure case: \(error)")
                }
            }

            let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            #expect(
                !names.contains { $0.hasPrefix(".unreadable-") },
                "major version mismatch must abort before archiving")

            let reopened = try GRDBClipboardStore(directory: dir, passphrase: key)
            #expect(try await reopened.content(for: item.id) == .text(Self.needle))
        }

        @Test("Unexpected cipher_version major never creates a Keychain key")
        func unexpectedCipherMajorLeavesKeychainUntouched() throws {
            let fake = FakePassphraseKeychain()
            #expect(throws: SQLCipherKeying.Failure.self) {
                _ = try GRDBClipboardStore.encrypted(
                    directory: pinningTempDir(),
                    keychain: KeychainPassphraseStore(operations: fake),
                    rawKeyAdoption: false, expectedCipherMajor: 5)
            }
            #expect(fake.adds == 0)
        }

        @Test("Frozen SQLCipher 4 reference database opens cleanly with format-4 pinning")
        func referenceSQLCipher4DatabaseOpensWithPinnedFormat() async throws {
            let dir = pinningTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

            let dbURL = dir.appendingPathComponent("gancho.sqlite")
            try SQLCipher4ReferenceFixture.databaseBytes.write(to: dbURL, options: .atomic)

            let opened = try GRDBClipboardStore(
                directory: dir, passphrase: SQLCipher4ReferenceFixture.knownKey)
            let item = ClipItem(
                kind: .text, preview: "sqlcipher-4",
                contentHash: ClipItem.hash(of: Self.needle, kind: .text))
            try await opened.insert(item, content: .text(Self.needle))
            #expect(try await opened.content(for: item.id) == .text(Self.needle))

            var readConfig = Configuration()
            readConfig.readonly = true
            readConfig.prepareDatabase { db in
                try SQLCipherKeying.configure(db, key: SQLCipher4ReferenceFixture.knownKey)
            }
            let reader = try DatabaseQueue(path: dbURL.path, configuration: readConfig)
            let marker = try await reader.read { db in
                try String.fetchOne(db, sql: "SELECT marker FROM sqlcipher4_fixture LIMIT 1")
            }
            #expect(marker == SQLCipher4ReferenceFixture.expectedMarker)
        }

        @Test(
            "Unexpected cipher_version major leaves plaintext store untouched with no .encrypting")
        func unexpectedCipherMajorLeavesPlaintextStoreUntouched() async throws {
            let dir = pinningTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }

            let item = ClipItem(
                kind: .text, preview: "plaintext-keep",
                contentHash: ClipItem.hash(of: Self.needle, kind: .text))
            var plain: GRDBClipboardStore? = try GRDBClipboardStore(directory: dir)
            try await plain?.insert(item, content: .text(Self.needle))
            plain = nil

            let key = try pinningTestKey()
            do {
                _ = try GRDBClipboardStore(
                    directory: dir, passphrase: key, expectedCipherMajor: 5)
                Issue.record("expected unsupportedMajorVersion failure")
            } catch let error as SQLCipherKeying.Failure {
                if case .unsupportedMajorVersion(_, let expectedMajor) = error {
                    #expect(expectedMajor == 5)
                } else {
                    Issue.record("unexpected SQLCipherKeying.Failure: \(error)")
                }
            }

            let dbURL = dir.appendingPathComponent("gancho.sqlite")
            let header = try Data(contentsOf: dbURL).prefix(16)
            #expect(header == Data("SQLite format 3\u{0}".utf8))
            #expect(
                !FileManager.default.fileExists(atPath: dbURL.path + ".encrypting"),
                "major mismatch must reject before ATTACH creates .encrypting")

            let migrated = try GRDBClipboardStore(directory: dir, passphrase: key)
            #expect(try await migrated.content(for: item.id) == .text(Self.needle))
        }

        @Test("Unexpected cipher_version major aborts raw-key adoption without touching the store")
        func unexpectedCipherMajorAbortsRawKeyAdoption() async throws {
            let nonexistent = pinningTempDir()
            defer { try? FileManager.default.removeItem(at: nonexistent) }
            let key = try pinningTestKey()

            do {
                _ = try GRDBClipboardStore.encryptedRawKeyAdopting(
                    directory: nonexistent, passphrase: key, expectedCipherMajor: 5)
                Issue.record("expected unsupportedMajorVersion failure")
            } catch is SQLCipherKeying.Failure {
                // Expected.
            }
            #expect(
                !FileManager.default.fileExists(atPath: nonexistent.path),
                "major mismatch must reject before creating the store directory")

            let dir = pinningTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            var seeded: GRDBClipboardStore? = try GRDBClipboardStore(
                directory: dir, passphrase: key)
            let item = ClipItem(
                kind: .text, preview: "raw-keep",
                contentHash: ClipItem.hash(of: Self.needle, kind: .text))
            try await seeded?.insert(item, content: .text(Self.needle))
            seeded = nil

            do {
                _ = try GRDBClipboardStore.openEncryptedRawKeyAdopting(
                    directory: dir, key: try pinningTestKey(), keyIsFresh: true,
                    expectedCipherMajor: 5)
                Issue.record("expected unsupportedMajorVersion failure")
            } catch is SQLCipherKeying.Failure {
                // Expected.
            }
            let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            #expect(!names.contains { $0.hasPrefix(".unreadable-") })
            let reopened = try GRDBClipboardStore(directory: dir, passphrase: key)
            #expect(try await reopened.content(for: item.id) == .text(Self.needle))
        }

        @Test(
            "Open failure classification separates wrong key, first-page corrupt, and codec mismatch"
        )
        func openFailureClassification() async throws {
            let notADB = DatabaseError(
                resultCode: .SQLITE_NOTADB, message: "file is not a database")
            let firstPageCorrupt = DatabaseError(
                resultCode: .SQLITE_CORRUPT,
                message: "database disk image is malformed",
                sql: "SELECT * FROM sqlite_master LIMIT 1")
            let midQueryCorrupt = DatabaseError(
                resultCode: .SQLITE_CORRUPT,
                message: "database disk image is malformed",
                sql: "SELECT * FROM clip")
            let wrongMajor = SQLCipherKeying.Failure.unsupportedMajorVersion(
                found: "5.0.0", expectedMajor: 4)

            #expect(GRDBClipboardStore.classifyOpenFailure(notADB) == .wrongKey)
            #expect(GRDBClipboardStore.isDecryptionFailure(notADB))

            #expect(GRDBClipboardStore.classifyOpenFailure(firstPageCorrupt) == .firstPageCorrupt)
            #expect(
                !GRDBClipboardStore.isDecryptionFailure(firstPageCorrupt),
                "first-page SQLITE_CORRUPT must not trigger automatic archive recovery")

            #expect(GRDBClipboardStore.classifyOpenFailure(midQueryCorrupt) == .other)
            #expect(!GRDBClipboardStore.isDecryptionFailure(midQueryCorrupt))

            #expect(GRDBClipboardStore.classifyOpenFailure(wrongMajor) == .unsupportedCipherVersion)
            #expect(!GRDBClipboardStore.isDecryptionFailure(wrongMajor))

            // Verify GRDB's own validateFormat() populates formatValidationSQL on a live open failure.
            let dir = pinningTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try SQLCipher4ReferenceFixture.databaseBytes.write(
                to: dir.appendingPathComponent("gancho.sqlite"), options: .atomic)
            do {
                _ = try GRDBClipboardStore(directory: dir, passphrase: try pinningTestKey())
                Issue.record("expected wrong-key DatabaseError")
            } catch let dbError as DatabaseError {
                #expect(dbError.resultCode == .SQLITE_NOTADB)
                #expect(dbError.sql == GRDBClipboardStore.formatValidationSQL)
            }
        }

        @Test("Production SQLCipher keying and export primitives stay centralized")
        func productionUsePassphraseIsCentralized() throws {
            let sourcesRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Sources/GanchoKit", isDirectory: true)
            let enumerator = try #require(FileManager.default.enumerator(atPath: sourcesRoot.path))
            var usePassphraseFiles: [String] = []
            var rawPragmaKeyFiles: [String] = []
            var changePassphraseFiles: [String] = []
            var exportFiles: [String] = []
            while let rel = enumerator.nextObject() as? String {
                guard rel.hasSuffix(".swift") else { continue }
                let content = try String(
                    contentsOf: sourcesRoot.appendingPathComponent(rel), encoding: .utf8)
                let codeLines = content.split(separator: "\n", omittingEmptySubsequences: false)
                    .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                if codeLines.contains(where: { $0.contains("usePassphrase(") }) {
                    usePassphraseFiles.append(rel)
                }
                if codeLines.contains(where: {
                    $0.contains("PRAGMA key") || $0.contains("PRAGMA rekey")
                }) {
                    rawPragmaKeyFiles.append(rel)
                }
                if codeLines.contains(where: { $0.contains("changePassphrase(") }) {
                    changePassphraseFiles.append(rel)
                }
                if codeLines.contains(where: {
                    $0.contains("sqlcipher_export") || $0.contains("KEY '")
                }) {
                    exportFiles.append(rel)
                }
            }
            #expect(usePassphraseFiles.sorted() == ["SQLCipherKeying.swift"])
            #expect(rawPragmaKeyFiles.isEmpty)
            #expect(changePassphraseFiles.sorted() == ["RawKeyAdoption.swift"])
            #expect(exportFiles.sorted() == ["GRDBClipboardStore.swift"])
        }
    }

#endif
