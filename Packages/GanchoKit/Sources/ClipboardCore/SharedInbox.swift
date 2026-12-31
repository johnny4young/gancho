import CryptoKit
import Foundation
import GanchoKit

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// File-based capture handoff between the share extension and the host app,
/// drained safely by the app and its extensions under a cross-process `flock`.
///
/// The share extension lives ~seconds and drops one JSON file per capture into
/// the shared App Group container. The host app, keyboard, widgets, App Intents,
/// and background refresh coordinate drains via `<inbox>/.drain.lock` and
/// SQLite `inbox_receipt` rows so concurrent drains never duplicate or drop a
/// delivery.
///
/// With a `key`, deposits are sealed via `SealedEnvelope` so queued captures
/// never sit as plaintext in the container between the extension's write and
/// the next drain.
public struct SharedInbox: Sendable {
    public enum ScanOrder: Sendable {
        case oldestFirst
        case newestFirst
    }

    enum DrainLockError: Error, Sendable {
        case contended
        case unavailable(Int32)
    }

    /// Exclusive non-blocking POSIX lock on `<directory>/.drain.lock`.
    /// `deinit` is the sole unlock and close site to prevent double-close and
    /// guarantee release on every throw or cancellation path.
    struct DrainLock: ~Copyable {
        private let fd: Int32

        fileprivate init(fd: Int32) {
            self.fd = fd
        }

        deinit {
            _ = flock(fd, LOCK_UN)
            _ = close(fd)
        }
    }

    /// App Group shared by the iOS app and its extensions. Must match the
    /// `com.apple.security.application-groups` entitlement on every target.
    public static let appGroupID = "group.com.johnny4young.gancho"

    private let directory: URL
    private let key: Data?

    /// Injectable directory so behavior is unit-testable without
    /// entitlements; production callers use `inAppGroup(key:)`.
    ///
    /// `key` is the store's content key (`StoreContentKey.load`). With a key,
    /// deposits are AES-GCM sealed and drains unseal. The nil case exists ONLY
    /// so tests can write the legacy plaintext shape that a drain must still
    /// accept; production goes through `inAppGroup(key:)`, which requires one.
    ///
    /// Deliberately INTERNAL. Leaving it public would let any client of this
    /// package construct a keyless inbox and deposit plaintext clipboard
    /// content — the exact exposure the seal exists to prevent — with nothing
    /// but a doc comment discouraging it. The tests reach it through
    /// `@testable`, so the boundary costs them nothing and is enforced by the
    /// compiler rather than by convention.
    init(directory: URL, key: Data? = nil) {
        self.directory = directory
        self.key = key
    }

    /// Inbox inside the App Group container, or nil when the entitlement is
    /// missing (misconfigured target) — callers surface that, never crash.
    ///
    /// `key` is REQUIRED, and deliberately has no default: a deposit made
    /// without it lands as plaintext clipboard content in a container that
    /// survives until the app's next drain. Obtain it from
    /// `StoreContentKey.load(keychainAccessGroup:)`, and if that throws, do
    /// not deposit at all.
    public static func inAppGroup(key: Data) -> SharedInbox? {
        guard
            let container = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: appGroupID)
        else { return nil }
        return SharedInbox(
            directory: container.appendingPathComponent("inbox", isDirectory: true), key: key)
    }

    /// A capture plus the work the extension already did. Tier-0
    /// classification runs INSIDE the extension (deterministic, <5ms, tiny
    /// memory) so the app-side drain doesn't repeat it.
    public struct PreparedCapture: Sendable, Equatable, Codable {
        public var capture: PasteboardCapture
        public var kind: ClipContentKind?
        /// What the share sheet asked for; nil for an instant save and for
        /// files written before the sheet existed.
        public var choices: ShareChoices?

        public init(
            capture: PasteboardCapture, kind: ClipContentKind? = nil, choices: ShareChoices? = nil
        ) {
            self.capture = capture
            self.kind = kind
            self.choices = choices
        }
    }

    /// The title, boards and pin chosen in the share sheet, applied by the
    /// app when it drains the capture.
    public struct ShareChoices: Sendable, Equatable, Codable {
        public var title: String?
        public var boardIDs: [UUID]
        /// A board typed in the sheet; the app creates it, or reuses one with
        /// the same name.
        public var newBoardName: String?
        public var isPinned: Bool

        public init(
            title: String? = nil, boardIDs: [UUID] = [], newBoardName: String? = nil,
            isPinned: Bool = false
        ) {
            self.title = title
            self.boardIDs = boardIDs
            self.newBoardName = newBoardName
            self.isPinned = isPinned
        }
    }

    /// Persists one capture as its own file. Atomic write + UUID name: a
    /// crash mid-write never corrupts neighbors, drains never race writers.
    public func deposit(_ capture: PasteboardCapture) throws {
        try deposit(PreparedCapture(capture: capture))
    }

    public func deposit(_ prepared: PreparedCapture) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("\(UUID().uuidString).json")
        let encoded = try JSONEncoder().encode(prepared)
        let payload = try key.map { try SealedEnvelope.seal(encoded, key: $0) } ?? encoded
        // Data Protection is belt-and-suspenders under the seal: readable
        // after first unlock (drains can run from a background activation)
        // but never off a cold locked device.
        #if os(iOS)
            // File protection is an iOS data-protection feature; the option
            // constants are absent from the macOS SDK, so guard by platform.
            try payload.write(
                to: file,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
            try payload.write(to: file, options: .atomic)
        #endif
    }

    /// Opaque authority to acknowledge exactly the bytes that were read.
    /// Identity includes the existing filename and digest, so legacy names are
    /// supported and a replacement file cannot inherit an earlier receipt.
    public struct Delivery: Sendable, Equatable {
        public let id: String
        public let prepared: PreparedCapture
        fileprivate let fileName: String
        fileprivate let digest: Data
    }

    public struct Cursor: Sendable, Equatable {
        fileprivate let date: Date
        fileprivate let name: String
    }

    public struct ReadSummary: Sendable, Equatable {
        public let deliveries: [Delivery]
        public let poisoned: Int
        public let deferred: Int
        public let undeletable: Int
        /// Continue after this metadata key with the next batch. Nil means
        /// the scan reached the end of the inbox.
        public let nextCursor: Cursor?
    }

    /// Reads at most `limit` candidates without removing good deliveries.
    /// Authentication failures and files over `maxFileBytes` are deferred
    /// without loading oversized bytes into memory. Only confirmed invalid
    /// plaintext or successfully authenticated malformed JSON is poison.
    public func readPending(
        after cursor: Cursor? = nil,
        limit: Int = 64,
        order: ScanOrder = .oldestFirst,
        maxFileBytes: Int? = nil
    ) throws -> ReadSummary {
        let candidates = try orderedCandidates(after: cursor, order: order)
        let batch = Array(candidates.prefix(max(1, min(limit, 256))))
        var deliveries: [Delivery] = []
        var poisoned = 0
        var deferred = 0
        var undeletable = 0
        func discard(_ file: URL) {
            do {
                try FileManager.default.removeItem(at: file)
                poisoned += 1
            } catch { undeletable += 1 }
        }
        for (file, _) in batch {
            switch read(file, maxFileBytes: maxFileBytes) {
            case .delivery(let delivery): deliveries.append(delivery)
            case .malformed: discard(file)
            case .unreadable: deferred += 1
            }
        }
        return ReadSummary(
            deliveries: deliveries, poisoned: poisoned, deferred: deferred,
            undeletable: undeletable,
            nextCursor: candidates.count > batch.count ? batch.last?.1 : nil)
    }

    /// Number of queued `.json` delivery files; returns 0 when absent without
    /// creating the directory. Non-JSON files (including `.drain.lock`) are ignored.
    public func pendingFileCount() throws -> Int {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: directory.path)
                .filter { URL(fileURLWithPath: $0).pathExtension == "json" }
                .count
        } catch CocoaError.fileReadNoSuchFile {
            return 0
        }
    }

    /// Fast App Group pending count that avoids touching the Keychain or lock.
    public static func pendingFileCountInAppGroup() -> Int {
        guard
            let container = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: appGroupID)
        else { return 0 }
        let directory = container.appendingPathComponent("inbox", isDirectory: true)
        return (try? SharedInbox(directory: directory, key: nil).pendingFileCount()) ?? 0
    }

    func directoryExists() -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    func acquireDrainLock() throws(DrainLockError) -> DrainLock {
        let lockPath = directory.appendingPathComponent(".drain.lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw .unavailable(errno)
        }
        #if os(iOS)
            // Class C (completeUntilFirstUserAuthentication) matches deposit()
            // so background refresh drains never hit EPERM while locked.
            if fcntl(fd, F_SETPROTECTIONCLASS, Int32(3)) == -1 {
                let code = errno
                _ = close(fd)
                throw .unavailable(code)
            }
        #endif
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            _ = close(fd)
            if code == EWOULDBLOCK || code == EAGAIN {
                throw .contended
            }
            throw .unavailable(code)
        }
        return DrainLock(fd: fd)
    }

    /// Pruning receipts is safe only once every delivery file is gone. A failed
    /// directory read must throw rather than silently authorize pruning.
    public func hasPendingFiles() throws -> Bool {
        try pendingFileCount() > 0
    }

    private enum FileRead {
        case delivery(Delivery)
        /// Readable bytes that are not a capture: safe to discard now.
        case malformed
        /// Not read or not authenticated, even if the file is old.
        case unreadable
    }

    private func read(_ file: URL, maxFileBytes: Int?) -> FileRead {
        let raw: Data
        if let maxFileBytes {
            guard let bounded = Self.readBounded(file, maxFileBytes: maxFileBytes) else {
                return .unreadable
            }
            raw = bounded
        } else {
            let values = try? file.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values?.isRegularFile == true, values?.isSymbolicLink != true,
                let loaded = try? Data(contentsOf: file)
            else {
                return .unreadable
            }
            raw = loaded
        }
        let data: Data
        if SealedEnvelope.isSealed(raw) {
            guard let key, let opened = try? SealedEnvelope.open(raw, key: key) else {
                return .unreadable
            }
            data = opened
        } else {
            data = raw
        }
        let prepared =
            (try? JSONDecoder().decode(PreparedCapture.self, from: data))
            ?? (try? JSONDecoder().decode(PasteboardCapture.self, from: data)).map {
                PreparedCapture(capture: $0)
            }
        guard let prepared else { return .malformed }
        let digest = Data(SHA256.hash(data: raw))
        var identity = Data(file.lastPathComponent.utf8)
        identity.append(0)
        identity.append(digest)
        let id = SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
        return .delivery(
            Delivery(id: id, prepared: prepared, fileName: file.lastPathComponent, digest: digest))
    }

    private static func readBounded(_ file: URL, maxFileBytes: Int) -> Data? {
        guard maxFileBytes >= 0 else { return nil }
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { _ = close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
            (info.st_mode & S_IFMT) == S_IFREG,
            info.st_size >= 0,
            Int64(info.st_size) <= Int64(maxFileBytes)
        else { return nil }
        var data = Data()
        let chunkLimit = min(64 * 1024, max(1, maxFileBytes))
        var buffer = [UInt8](repeating: 0, count: chunkLimit)
        while true {
            let remaining = maxFileBytes - data.count
            let toRead = remaining == Int.max ? chunkLimit : min(chunkLimit, remaining + 1)
            let readCount = buffer.withUnsafeMutableBytes { rawBuffer -> Int in
                guard let base = rawBuffer.baseAddress else { return -1 }
                #if canImport(Darwin)
                    return Darwin.read(fd, base, toRead)
                #else
                    return Glibc.read(fd, base, toRead)
                #endif
            }
            if readCount == 0 { return data }
            if readCount < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if readCount > remaining { return nil }
            data.append(contentsOf: buffer[..<readCount])
        }
    }

    /// Call only after an atomic durable insert/receipt or a confirmed receipt
    /// replay. Failure leaves the file for another attempt; absence is already
    /// acknowledged. Never delete a replaced file or traverse a symlink.
    public func acknowledge(_ delivery: Delivery) throws {
        let file = directory.appendingPathComponent(delivery.fileName)
        do {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw CocoaError(.fileReadUnknown)
            }
            let raw = try Data(contentsOf: file)
            guard Data(SHA256.hash(data: raw)) == delivery.digest else {
                throw CocoaError(.fileReadUnknown)
            }
            try FileManager.default.removeItem(at: file)
        } catch CocoaError.fileReadNoSuchFile {
            return
        }
    }

    private func orderedCandidates(
        after cursor: Cursor?, order: ScanOrder
    ) throws -> [(URL, Cursor)] {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [
                    .creationDateKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey
                ])
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        return files.filter { $0.pathExtension == "json" }.map { file in
            (
                file,
                Cursor(
                    date: (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate)
                        ?? .distantPast,
                    name: file.lastPathComponent)
            )
        }.sorted { Self.precedes($0.1, $1.1, order: order) }.filter { entry in
            cursor.map { Self.precedes($0, entry.1, order: order) } ?? true
        }
    }

    private static func precedes(_ lhs: Cursor, _ rhs: Cursor, order: ScanOrder) -> Bool {
        if lhs.date == rhs.date {
            if lhs.name == rhs.name { return false }
            return order == .oldestFirst ? lhs.name < rhs.name : lhs.name > rhs.name
        }
        return order == .oldestFirst ? lhs.date < rhs.date : lhs.date > rhs.date
    }
}
