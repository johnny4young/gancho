import Foundation
import GRDB
import Testing

@testable import GanchoKit

/// The seam just bridges to GRDB's notifications; the actual lock-release
/// behavior remains a physical-device qualification gate. Here we prove the
/// notification seam and restore lifecycle state after every test.
@Suite("DatabaseSuspension — GRDB notification seam", .serialized)
struct DatabaseSuspensionTests {
    @Test("suspend() posts GRDB's suspend notification")
    func suspendPostsNotification() async {
        defer { DatabaseSuspension.resume() }
        await confirmation { confirmed in
            let token = NotificationCenter.default.addObserver(
                forName: Database.suspendNotification, object: nil, queue: nil
            ) { _ in confirmed() }
            defer { NotificationCenter.default.removeObserver(token) }
            DatabaseSuspension.suspend()
        }
    }

    @Test("resume() posts GRDB's resume notification")
    func resumePostsNotification() async {
        await confirmation { confirmed in
            let token = NotificationCenter.default.addObserver(
                forName: Database.resumeNotification, object: nil, queue: nil
            ) { _ in confirmed() }
            defer { NotificationCenter.default.removeObserver(token) }
            DatabaseSuspension.resume()
        }
    }

    @Test("The search index scrub may write only between resume() and suspend()")
    func suspensionMovesTheScrubGate() {
        defer { DatabaseSuspension.resume() }
        DatabaseSuspension.suspend()
        #expect(!ClipIndexScrubGate.shared.isOpen)
        DatabaseSuspension.resume()
        #expect(ClipIndexScrubGate.shared.isOpen)
    }

    @Test("GRDB refuses writes on a suspended store but not checkpoints")
    func suspensionDoesNotStopACheckpoint() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-suspend-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var configuration = Configuration()
        configuration.observesSuspensionNotifications = true
        let pool = try DatabasePool(
            path: dir.appendingPathComponent("t.sqlite").path, configuration: configuration)
        try await pool.write { try $0.execute(sql: "CREATE TABLE t(x)") }

        defer { DatabaseSuspension.resume() }
        DatabaseSuspension.suspend()
        await #expect(throws: DatabaseError.self) {
            try await pool.write { try $0.execute(sql: "INSERT INTO t VALUES (1)") }
        }
        let wal = try await pool.writeWithoutTransaction { try $0.checkpoint(.passive) }
        #expect(wal.checkpointedFrameCount > 0)
        #expect(wal.checkpointedFrameCount == wal.walFrameCount)

        // An interrupt sent just before a checkpoint aborts it, unless a statement
        // starts in between and clears it.
        DatabaseSuspension.resume()
        try await pool.write { try $0.execute(sql: "INSERT INTO t VALUES (1)") }
        try await pool.writeWithoutTransaction { db in
            pool.interrupt()
            let error = #expect(throws: DatabaseError.self) { try db.checkpoint(.passive) }
            #expect(error?.resultCode == .SQLITE_INTERRUPT)
            pool.interrupt()
            _ = try Int.fetchOne(db, sql: "SELECT 1")
            #expect(try db.checkpoint(.passive).checkpointedFrameCount > 0)
        }
    }
}
