import Foundation
import GanchoKit
import Synchronization
import Testing

@testable import ClipboardCore

private actor SuspendedInboxCommit {
    private var waiting: CheckedContinuation<Void, Never>?
    private var entered: CheckedContinuation<Void, Never>?
    private var didEnter = false
    func commit() async {
        didEnter = true
        entered?.resume()
        entered = nil
        await withCheckedContinuation { waiting = $0 }
    }
    func waitUntilEntered() async {
        if didEnter { return }
        await withCheckedContinuation { entered = $0 }
    }
    func release() {
        waiting?.resume()
        waiting = nil
    }
}

@Suite("Shared inbox — read commit acknowledge", .timeLimit(.minutes(1)))
struct SharedInboxDrainerTests {
    private func fixture() throws -> (SharedInbox, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "inbox-drainer-\(UUID())")
        let inbox = SharedInbox(directory: directory, key: Data(repeating: 0xC3, count: 32))
        try inbox.deposit(PasteboardCapture(text: "synthetic queued"))
        return (inbox, directory)
    }

    @Test("A refused commit remains retryable with stable identity")
    func failedCommit() async throws {
        let (inbox, directory) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let before = try #require(inbox.readPending().deliveries.first)
        let drainer = SharedInboxDrainer()
        let failure = try await drainer.drain(inbox) { _ in throw CocoaError(.fileWriteOutOfSpace) }
        #expect(failure.failed == 1)
        #expect(failure.acknowledged == 0)
        #expect(try inbox.readPending().deliveries.first == before)
        let success = try await drainer.drain(inbox) { delivery in #expect(delivery.id == before.id)
        }
        #expect(success.acknowledged == 1)
        #expect(try inbox.readPending().deliveries.isEmpty)
    }

    @Test("Suspended commit serializes drains; cancellation leaves unacknowledged bytes")
    func reentrancyAndCancellation() async throws {
        let (inbox, directory) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let drainer = SharedInboxDrainer()
        let gate = SuspendedInboxCommit()
        let active = Task { try await drainer.drain(inbox) { _ in await gate.commit() } }
        await gate.waitUntilEntered()
        let other = try await drainer.drain(inbox) { _ in Issue.record("reentrant commit") }
        #expect(other.isBusy)
        active.cancel()
        await gate.release()
        #expect(try await active.value.acknowledged == 0)
        #expect(try inbox.readPending().deliveries.count == 1)
        #expect(try await drainer.drain(inbox) { _ in }.acknowledged == 1)
    }

    @Test("One drain sweeps every batch and keeps a failed file for the next drain")
    func sweepsPastBatchSize() async throws {
        let (inbox, directory) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        for index in 0..<4 { try inbox.deposit(PasteboardCapture(text: "synthetic \(index)")) }
        let failing = try #require(inbox.readPending().deliveries.first).id
        let drainer = SharedInboxDrainer(batchSize: 2)
        let report = try await drainer.drain(inbox) { delivery in
            if delivery.id == failing { throw CocoaError(.fileWriteOutOfSpace) }
        }
        #expect(report.failed == 1)
        #expect(report.acknowledged == 4)
        #expect(try inbox.readPending().deliveries.map(\.id) == [failing])
        #expect(try await drainer.drain(inbox) { _ in }.acknowledged == 1)
    }

    @Test("A drain requested mid-drain sweeps again instead of waiting for later")
    func busyRequestReruns() async throws {
        let (inbox, directory) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let drainer = SharedInboxDrainer()
        let gate = SuspendedInboxCommit()
        let active = Task {
            try await drainer.drain(inbox) { delivery in
                if delivery.prepared.capture.textRepresentation == "synthetic queued" {
                    await gate.commit()
                }
            }
        }
        await gate.waitUntilEntered()
        try inbox.deposit(PasteboardCapture(text: "synthetic late"))
        #expect(try await drainer.drain(inbox) { _ in }.isBusy)
        await gate.release()
        #expect(try await active.value.acknowledged == 2)
        #expect(try inbox.readPending().deliveries.isEmpty)
    }

    @Test("Acknowledgement cannot remove replaced content")
    func replacedFile() throws {
        let (inbox, directory) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let delivery = try #require(inbox.readPending().deliveries.first)
        let file = try #require(
            FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .first)
        try JSONEncoder().encode(PasteboardCapture(text: "synthetic replacement")).write(
            to: file, options: .atomic)
        #expect(throws: (any Error).self) { try inbox.acknowledge(delivery) }
        let replacement = try #require(inbox.readPending().deliveries.first)
        #expect(replacement.id != delivery.id)
        try inbox.acknowledge(replacement)
        try inbox.acknowledge(replacement)
    }

    @Test("An acknowledgement IO failure retains work after a successful commit")
    func failedAck() async throws {
        let (inbox, directory) = try fixture()
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let result = try await SharedInboxDrainer().drain(inbox) { _ in
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o500], ofItemAtPath: directory.path)
        }
        #expect(result.undeletable == 1)
        #expect(result.acknowledged == 0)
        #expect(try inbox.readPending().deliveries.count == 1)
    }

    private func spawnLockHolder(for lockFile: URL) throws -> (Process, Pipe) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "python3", "-c",
            """
            import fcntl, os, sys
            path = sys.argv[1]
            os.makedirs(os.path.dirname(path), exist_ok=True)
            fd = os.open(path, os.O_CREAT | os.O_RDWR, 0o600)
            fcntl.flock(fd, fcntl.LOCK_EX)
            sys.stdout.write("LOCKED\\n")
            sys.stdout.flush()
            sys.stdin.read()
            fcntl.flock(fd, fcntl.LOCK_UN)
            os.close(fd)
            """,
            lockFile.path
        ]
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        try process.run()
        var line = Data()
        while let byte = try stdoutPipe.fileHandleForReading.read(upToCount: 1), !byte.isEmpty {
            line.append(byte)
            if byte == Data([0x0A]) { break }
        }
        #expect(String(data: line, encoding: .utf8) == "LOCKED\n")
        return (process, stdinPipe)
    }

    private func releaseLockHolder(_ process: Process, _ stdinPipe: Pipe) {
        try? stdinPipe.fileHandleForWriting.close()
        let deadline = ContinuousClock.now + .seconds(2)
        while process.isRunning, ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }

    @Test("Cross-process flock contention leaves deliveries queued until released")
    func crossProcessLockContention() async throws {
        let (inbox, directory) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let lockFile = directory.appendingPathComponent(".drain.lock")
        let (holder, stdinPipe) = try spawnLockHolder(for: lockFile)
        var released = false
        defer { if !released { releaseLockHolder(holder, stdinPipe) } }

        let commits = Mutex(0)
        let blocked = try await SharedInboxDrainer().drain(inbox) { _ in
            commits.withLock { $0 += 1 }
            return .acknowledge
        }
        #expect(blocked.lockedByOtherProcess)
        #expect(blocked.acknowledged == 0)
        #expect(commits.withLock { $0 } == 0)
        #expect(try inbox.pendingFileCount() == 1)

        releaseLockHolder(holder, stdinPipe)
        released = true
        let unblocked = try await SharedInboxDrainer().drain(inbox) { _ in .acknowledge }
        #expect(!unblocked.lockedByOtherProcess)
        #expect(unblocked.acknowledged == 1)
        #expect(try inbox.pendingFileCount() == 0)
    }

    @Test("Mid-sweep flock contention preserves accumulated report counts")
    func midSweepLockContentionPreservesReport() async throws {
        let (inbox, directory) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        try inbox.deposit(PasteboardCapture(text: "synthetic second"))
        let lockFile = directory.appendingPathComponent(".drain.lock")
        let holder = Mutex<(Process, Pipe)?>(nil)
        defer {
            if let active = holder.withLock({ $0 }) {
                releaseLockHolder(active.0, active.1)
            }
        }

        let seen = Mutex(0)
        let report = try await SharedInboxDrainer().drain(
            inbox,
            commit: { _ in
                seen.withLock { $0 += 1 }
                return .acknowledge
            },
            afterUnlock: { _ in
                if seen.withLock({ $0 }) == 1 {
                    let spawned = try? spawnLockHolder(for: lockFile)
                    holder.withLock { $0 = spawned }
                }
            })
        #expect(report.acknowledged == 1)
        #expect(report.lockedByOtherProcess)
        #expect(try inbox.pendingFileCount() == 1)
    }

    @Test("pendingFileCount excludes non-json files and missing inbox stays absent")
    func pendingFileCountAndMissingDirectory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "inbox-missing-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let inbox = SharedInbox(directory: directory, key: Data(repeating: 0xC3, count: 32))
        #expect(try inbox.pendingFileCount() == 0)
        let emptyReport = try await SharedInboxDrainer().drain(inbox) { _ in .acknowledge }
        #expect(emptyReport == SharedInboxDrainer.Report())
        #expect(!FileManager.default.fileExists(atPath: directory.path))

        try inbox.deposit(PasteboardCapture(text: "one"))
        try Data().write(to: directory.appendingPathComponent(".drain.lock"))
        try Data("note".utf8).write(to: directory.appendingPathComponent("notes.txt"))
        #expect(try inbox.pendingFileCount() == 1)
    }

    @Test("maxFileBytes defers oversized files before reading while draining smaller files")
    func maxFileBytesPreReadSkip() async throws {
        let (inbox, directory) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        try inbox.deposit(PasteboardCapture(text: String(repeating: "x", count: 4096)))
        let small = PasteboardCapture(text: "small")
        try inbox.deposit(small)
        let drainer = SharedInboxDrainer(batchSize: 1, maxFileBytes: 1024, order: .newestFirst)
        let seenTexts = Mutex<[String]>([])
        let report = try await drainer.drain(inbox) { delivery in
            seenTexts.withLock { $0.append(delivery.prepared.capture.textRepresentation ?? "") }
            return .acknowledge
        }
        #expect(report.acknowledged == 2)
        #expect(report.deferred == 1)
        #expect(seenTexts.withLock { $0 }.contains("small"))
        #expect(try inbox.pendingFileCount() == 1)
    }

    @Test("maxFileBytes rejects symlink, directory, and missing targets while enforcing exact cap")
    func maxFileBytesRejectsSpecialFilesAndEnforcesExactCap() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "inbox-bounded-\(UUID())")
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent(
            "inbox-outside-\(UUID()).json")
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: outside)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let inbox = SharedInbox(directory: directory, key: nil)
        let validBytes = try JSONEncoder().encode(PasteboardCapture(text: "exact"))
        try validBytes.write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: directory.appendingPathComponent("link.json"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(
            at: directory.appendingPathComponent("missing.json"),
            withDestinationURL: outside.appendingPathExtension("absent"))
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("dir.json"), withIntermediateDirectories: false)
        try validBytes.write(to: directory.appendingPathComponent("exact.json"))

        let exact = try inbox.readPending(maxFileBytes: validBytes.count)
        #expect(exact.deliveries.count == 1)
        #expect(exact.deferred == 3)

        let tooSmall = try inbox.readPending(maxFileBytes: validBytes.count - 1)
        #expect(tooSmall.deliveries.isEmpty)
        #expect(tooSmall.deferred == 4)
    }

    @Test("Four failing older files do not block a newer good delivery")
    func headOfLineFailingFilesDoNotStarveNewer() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "inbox-hol-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let inbox = SharedInbox(directory: directory, key: Data(repeating: 0xC3, count: 32))
        for index in 0..<4 {
            try inbox.deposit(PasteboardCapture(text: "fail-\(index)"))
            try await Task.sleep(for: .milliseconds(10))
        }
        try inbox.deposit(PasteboardCapture(text: "good-link"))
        let drainer = SharedInboxDrainer(
            batchSize: 1, maxFailedCommits: 4, order: .newestFirst)
        let report = try await drainer.drain(inbox) { delivery in
            if delivery.prepared.capture.textRepresentation == "good-link" {
                return .acknowledge
            }
            throw CocoaError(.fileWriteUnknown)
        }
        #expect(report.acknowledged == 1)
        #expect(report.failed == 4)
        #expect(try inbox.pendingFileCount() == 4)
    }

    @Test("Sixteen newer deferred images do not starve an older link")
    func deferredImagesDoNotStarveOlderLink() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "inbox-deferred-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let inbox = SharedInbox(directory: directory, key: Data(repeating: 0xC3, count: 32))
        try inbox.deposit(PasteboardCapture(text: "https://example.com/older"))
        try await Task.sleep(for: .milliseconds(10))
        for index in 0..<16 {
            try inbox.deposit(
                .init(
                    capture: PasteboardCapture(
                        payload: .image(data: Data([UInt8(index)]), typeIdentifier: "public.png")),
                    kind: .image))
        }
        let drainer = SharedInboxDrainer(
            batchSize: 1, maxDeliveries: 4, maxFailedCommits: 4, order: .newestFirst)
        let report = try await drainer.drain(inbox) { delivery in
            if case .image = delivery.prepared.capture.payload { return .deferDelivery }
            return .acknowledge
        }
        #expect(report.acknowledged == 1)
        #expect(report.deferred == 16)
        #expect(report.failed == 0)
        #expect(try inbox.pendingFileCount() == 16)
    }

    @Test("afterUnlock runs with DrainLock released and cancel leaves delivery queued")
    func afterUnlockRunsUnlockedAndCancelDefersAck() async throws {
        let (inbox, directory) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let lockPath = directory.appendingPathComponent(".drain.lock").path
        let lockWasFreeInAfterUnlock = Mutex(false)
        let task = Task {
            try await SharedInboxDrainer().drain(
                inbox,
                commit: { _ in .acknowledge },
                afterUnlock: { _ in
                    let fd = open(lockPath, O_RDWR | O_CLOEXEC)
                    if fd >= 0 {
                        let free = flock(fd, LOCK_EX | LOCK_NB) == 0
                        if free { _ = flock(fd, LOCK_UN) }
                        close(fd)
                        lockWasFreeInAfterUnlock.withLock { $0 = free }
                    }
                    withUnsafeCurrentTask { $0?.cancel() }
                })
        }
        let report = try await task.value
        #expect(lockWasFreeInAfterUnlock.withLock { $0 })
        #expect(report.acknowledged == 0)
        #expect(try inbox.pendingFileCount() == 1)
    }
}
