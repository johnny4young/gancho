import Foundation
import Testing

@testable import GanchoKit

/// Expiry deletes without asking, so each copy must be provably superseded.
@Suite("ArchivedStoreRecovery — only superseded copies expire")
struct ArchivedCopiesExpiryTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let liveKey = String(repeating: "b2", count: 32)
    private let lostKey = String(repeating: "c3", count: 32)

    private var keychain: KeychainPassphraseStore {
        KeychainPassphraseStore(operations: RecoveryMemoryKeychain(local: liveKey, sync: nil))
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-expiry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// A store with one clip in `folder`.
    @discardableResult
    private func seedStore(in folder: URL, key: String) async throws -> GRDBClipboardStore {
        let store = try GRDBClipboardStore(directory: folder, passphrase: key)
        _ = try await store.insert(
            ClipItem(kind: .text, preview: "clip", contentHash: "clip"), content: .text("clip"))
        return store
    }

    private func addCopy(
        _ prefix: String, daysOld: Int, key: String? = nil, in directory: URL
    ) async throws -> String {
        let date = now.addingTimeInterval(-Double(daysOld) * 86_400)
        let name = "\(prefix)\(Int(date.timeIntervalSince1970))-\(UUID().uuidString.prefix(8))"
        let folder = directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await seedStore(in: folder, key: key ?? liveKey)
        return name
    }

    private func copies(in directory: URL) throws -> Set<String> {
        let prefixes = [
            ".unreadable-", ".replaced-by-restore-", ".merged-archive-", ".set-aside-by-undo-",
            ".deleting-"
        ]
        return try Set(
            FileManager.default.contentsOfDirectory(atPath: directory.path).filter { name in
                prefixes.contains { name.hasPrefix($0) }
            })
    }

    /// The pass that notes the expired copies, then the last one of a day of passes.
    private func pruneAfterWait(
        _ directory: URL, beside store: GRDBClipboardStore?, floor: Date? = nil, days: Double = 0
    ) async throws -> Int {
        #expect(try await prune(directory, beside: store, floor: floor, days: days) == 0)
        var wait = ArchivedCopyExpiryWait(in: directory)
        for name in wait.entries.keys {
            wait.entries[name]?.observed =
                ArchivedCopyExpiryWait.required - ArchivedCopyExpiryWait.longestGap
        }
        try wait.save(in: directory)
        return try await prune(
            directory, beside: store, floor: floor, days: days + hours(1))
    }

    private func hours(_ count: Double) -> Double { count / 24 }

    private func prune(
        _ directory: URL, beside store: GRDBClipboardStore?, floor: Date? = nil, days: Double = 0
    ) async throws -> Int {
        try await ArchivedStoreRecovery.pruneExpiredArchivedCopies(
            in: directory, beside: store, keychain: keychain, expiryFloor: floor,
            now: now.addingTimeInterval(days * 86_400)
        ).deleted.folders
    }

    @Test("Expiry counts from the first launch that knows about it")
    func activationFloor() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let live = try await seedStore(in: directory, key: liveKey)
        for prefix in [".replaced-by-restore-", ".merged-archive-"] {
            _ = try await addCopy(prefix, daysOld: 90, in: directory)
        }

        let suiteName = "gancho.expiry.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let floor = ArchivedStoreRecovery.expiryActivationDate(in: defaults, now: now)
        #expect(floor == now)
        #expect(
            ArchivedStoreRecovery.expiryActivationDate(
                in: defaults, now: now.addingTimeInterval(3600)) == now)
        #expect(
            ArchivedStoreRecovery.deletableArchivedCopies(
                in: directory, keychain: keychain, expiryFloor: floor
            ).earliestExpiry
                == now.addingTimeInterval(ArchivedStoreRecovery.archivedCopyRetentionInterval))

        #expect(try await prune(directory, beside: live, floor: floor, days: 29) == 0)
        let fresh = try await addCopy(".merged-archive-", daysOld: -10, in: directory)
        #expect(try await pruneAfterWait(directory, beside: live, floor: floor, days: 31) == 2)
        #expect(try copies(in: directory) == [fresh])
    }

    @Test("A copy that doesn’t open, or that nothing superseded, never expires")
    func keepsUnprovenCopies() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let live = try await seedStore(in: directory, key: liveKey)
        var kept: Set<String> = []
        for (prefix, key) in [
            (".replaced-by-restore-", lostKey), (".merged-archive-", lostKey),
            (".unreadable-", liveKey), (".set-aside-by-undo-", liveKey)
        ] {
            kept.insert(try await addCopy(prefix, daysOld: 90, key: key, in: directory))
        }
        #expect(
            ArchivedStoreRecovery.deletableArchivedCopies(in: directory, keychain: keychain)
                .earliestExpiry == nil)
        for prefix in [".replaced-by-restore-", ".merged-archive-", ".deleting-"] {
            _ = try await addCopy(prefix, daysOld: 90, in: directory)
        }

        #expect(try await pruneAfterWait(directory, beside: live) == 3)
        #expect(try copies(in: directory) == kept)
    }

    @Test("Nothing expires without this folder’s own open store and its history")
    func needsHealthyLiveStore() async throws {
        let directory = try makeDirectory()
        let elsewhere = try makeDirectory()
        defer {
            for folder in [directory, elsewhere] { try? FileManager.default.removeItem(at: folder) }
        }
        let copy = try await addCopy(".replaced-by-restore-", daysOld: 90, in: directory)
        let other = try await seedStore(in: elsewhere, key: liveKey)
        #expect(try await prune(directory, beside: nil) == 0)
        #expect(try await prune(directory, beside: other) == 0)
        let live = try GRDBClipboardStore(directory: directory, passphrase: liveKey)
        #expect(try await prune(directory, beside: live) == 0)
        #expect(try copies(in: directory) == [copy])

        try await seedStore(in: directory, key: liveKey)
        #expect(try await pruneAfterWait(directory, beside: live) == 1)
    }

    @Test("A copy made before a history was lost never expires; a later one does")
    func keepsCopiesOlderThanALostHistory() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let live = try await seedStore(in: directory, key: liveKey)
        var kept: Set<String> = [
            try await addCopy(".unreadable-", daysOld: 60, key: lostKey, in: directory)
        ]
        for prefix in [".replaced-by-restore-", ".merged-archive-"] {
            kept.insert(try await addCopy(prefix, daysOld: 90, in: directory))
        }
        #expect(
            ArchivedStoreRecovery.deletableArchivedCopies(in: directory, keychain: keychain)
                .earliestExpiry == nil)
        #expect(
            ArchivedStoreRecovery.discover(in: directory, keychain: keychain).map(\.expiresAt)
                == [nil])

        _ = try await addCopy(".merged-archive-", daysOld: 40, in: directory)
        #expect(try await pruneAfterWait(directory, beside: live) == 1)
        #expect(try copies(in: directory) == kept)
    }

    @Test("Nothing expires while a restore is scheduled")
    func waitsForPendingRestore() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let live = try await seedStore(in: directory, key: liveKey)
        let copy = try await addCopy(".merged-archive-", daysOld: 90, in: directory)
        try Data("{}".utf8).write(
            to: directory.appendingPathComponent(ArchivedStoreRecovery.pendingRestoreJournalName))
        await #expect(throws: ArchivedStoreRecovery.Failure.recoveryInProgress) {
            _ = try await prune(directory, beside: live)
        }
        #expect(try copies(in: directory) == [copy])
    }

    @Test("Deleting one archive leaves the others and the store")
    func deletesOnlyTheNamedArchive() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let live = try await seedStore(in: directory, key: liveKey)
        let deleted = try await addCopy(".unreadable-", daysOld: 1, in: directory)
        let kept = try await addCopy(".unreadable-", daysOld: 2, in: directory)

        for (name, count) in [("blobs", 0), (deleted, 1)] {
            #expect(
                try ArchivedStoreRecovery.deleteArchivedCopy(named: name, in: directory)
                    .deleted.folders == count)
        }
        #expect(try copies(in: directory) == [kept])
        #expect(try await live.totalRowCount() == 1)
    }

    @Test("A clock set forward deletes nothing, however far it jumps between passes")
    func clockSetForward() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let live = try await seedStore(in: directory, key: liveKey)
        let copy = try await addCopy(".merged-archive-", daysOld: 1, in: directory)
        for days in [40, 41.5, 80, 400] {
            #expect(try await prune(directory, beside: live, days: days) == 0)
        }
        #expect(ArchivedCopyExpiryWait(in: directory).entries[copy]?.observed == 10_800.0)

        // Back to the real date, the copy is not expired and the wait is forgotten.
        #expect(try await prune(directory, beside: live, days: 0) == 0)
        #expect(ArchivedCopyExpiryWait(in: directory).entries.isEmpty)
        #expect(try copies(in: directory) == [copy])
    }

    @Test("A copy goes once passes have seen it expired for a day")
    func deletesAfterADayOfPasses() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let live = try await seedStore(in: directory, key: liveKey)
        _ = try await addCopy(".merged-archive-", daysOld: 40, in: directory)
        for hour in 0..<24 {
            #expect(try await prune(directory, beside: live, days: hours(Double(hour))) == 0)
        }
        #expect(try await prune(directory, beside: live, days: hours(23.5)) == 0)
        #expect(try await prune(directory, beside: live, days: hours(24)) == 1)
    }

    @Test("A clock set back starts the wait again")
    func clockSetBack() {
        let name = "copy"
        var wait = ArchivedCopyExpiryWait()
        wait.entries[name] = .init(observed: 80_000, lastSeen: now)
        let before = now.addingTimeInterval(-60)
        #expect(!wait.isRecent(for: [name], now: before))
        let restarted = wait.updated(for: [name], now: before)
        #expect(restarted.entries[name] == .init(observed: 0, lastSeen: before))
        #expect(!restarted.isOver(for: name))
    }

    @Test("A lost or damaged record of the wait means wait", arguments: [nil, "", "{", "{}"])
    func damagedWaitStartsAgain(record: String?) async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let live = try await seedStore(in: directory, key: liveKey)
        let copy = try await addCopy(".merged-archive-", daysOld: 40, in: directory)
        #expect(try await prune(directory, beside: live) == 0)
        let file = directory.appendingPathComponent(ArchivedCopyExpiryWait.filename)
        try FileManager.default.removeItem(at: file)
        if let record { try Data(record.utf8).write(to: file) }

        #expect(try await prune(directory, beside: live, days: 5) == 0)
        #expect(ArchivedCopyExpiryWait(in: directory).entries[copy]?.observed == 0)
        #expect(
            ArchivedStoreRecovery.deletableArchivedCopies(in: directory, keychain: keychain)
                .earliestExpiry == now.addingTimeInterval(6 * 86_400),
            "the date shown is the earliest day it can go")
        #expect(try copies(in: directory) == [copy])
    }
}
