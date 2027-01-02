import Foundation
import GanchoKit
import Testing

@testable import GanchoAppCore

@MainActor
@Suite("Backup restore session")
struct BackupRestoreSessionTests {
    private let url = URL(fileURLWithPath: "/backup.ganchoarchive")
    private let summary = GanchoArchive.RestoreSummary(inserted: 1, skippedDuplicates: 0)

    private func inspection(atRisk: Int) -> GanchoArchive.RestoreInspection {
        GanchoArchive.RestoreInspection(
            archiveVersion: 2, totalClips: 1, newClips: 1, duplicateClips: 0, boardsInArchive: 0,
            atRiskByWindow: atRisk, atRiskByExplicitExpiry: 0, atRiskBySensitive: 0)
    }

    @Test("At-risk clips leave a question that waits for an answer")
    func atRiskWaits() async {
        let session = BackupRestoreSession()
        await session.begin(url, in: 0) { _ in
            inspection(atRisk: 2)
        } restore: { _ in
            Issue.record("must ask first")
            return summary
        }
        #expect(session.pending?.url == url)
        #expect(session.pending?.inspection.atRiskProtectable == 2)
        #expect(session.isBusy)
        #expect(session.outcome == nil)

        await session.begin(url, in: 0) { _ in
            Issue.record("busy")
            return inspection(atRisk: 0)
        } restore: { _ in
            summary
        }

        // The dialog clears the question before its action runs.
        session.cancel()
        let ran = await session.confirm(in: 0) { _ in summary }
        #expect(ran)
        #expect(session.pending == nil)
        #expect(!session.isBusy)
        #expect(session.outcome == .restored(summary))
    }

    @Test("A second confirm while a restore is running returns false without clearing outcome")
    func concurrentConfirmReturnsFalse() async {
        let session = BackupRestoreSession()
        var resumeRestore: CheckedContinuation<GanchoArchive.RestoreSummary, Never>?
        let first = Task {
            await session.confirm(in: 0) { _ in
                await withCheckedContinuation { continuation in
                    resumeRestore = continuation
                }
            }
        }
        while resumeRestore == nil { await Task.yield() }
        let duplicate = await session.confirm(in: 0) { _ in
            Issue.record("duplicate confirm must not run")
            return summary
        }
        #expect(!duplicate)
        #expect(session.outcome == nil)
        resumeRestore?.resume(returning: summary)
        #expect(await first.value)
        #expect(session.outcome == .restored(summary))
    }

    @Test("With nothing at risk it restores right away, and failures are reported")
    func restoresOrFails() async {
        let session = BackupRestoreSession()
        await session.begin(url, in: 0) { _ in
            inspection(atRisk: 0)
        } restore: { _ in
            summary
        }
        #expect(session.outcome == .restored(summary))
        await session.begin(url, in: 0) { _ in
            throw CocoaError(.fileReadCorruptFile)
        } restore: { _ in
            summary
        }
        #expect(session.outcome == .failed)
        #expect(!session.isBusy)
    }

    @Test("A history that never opened reports a failure instead of doing nothing")
    func missingStoreFails() async {
        let session = BackupRestoreSession()
        await session.begin(url, in: Int?.none) { _ in
            inspection(atRisk: 0)
        } restore: { _ in
            summary
        }
        #expect(session.outcome == .failed)
        #expect(!session.isBusy)
    }

    @Test("The UI test backup has two clips past the default limit")
    func fixture() async throws {
        let backup = try await BackupRestoreUITestFixture.makeExpiredBackup()
        defer { BackupRestoreUITestFixture.discard(backup) }
        let root = backup.deletingLastPathComponent()
        let store = try GRDBClipboardStore(directory: root.appendingPathComponent("target"))
        let result = try await GanchoArchive.inspectRestore(
            from: backup, into: store, policy: RetentionPolicy())
        #expect(result.newClips == 3)
        #expect(result.atRiskProtectable == 2)
        BackupRestoreUITestFixture.discard(backup)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}
