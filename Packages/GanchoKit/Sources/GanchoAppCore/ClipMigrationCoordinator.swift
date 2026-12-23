import ClipboardCore
import Foundation
import GanchoAI
import GanchoKit

/// Owns the approve-after-preview migration workflow: source decoding, normal
/// classification and secret policy, a metadata-only dedupe dry run, and one
/// atomic destination transaction followed by sync enqueue. It imports no UI
/// framework and never logs source paths or clipboard content.
public struct ClipMigrationCoordinator: Sendable {
    /// A user-approved source. Creating this value performs no IO; `load(_:)`
    /// reads only after the file picker has returned approval.
    public enum Source: Sendable, Equatable {
        case csv(URL)
        case maccy(URL)

        /// File name safe to show in the review UI; the full path stays private.
        public var displayName: String {
            switch self {
            case .csv(let url), .maccy(let url): url.lastPathComponent
            }
        }
    }

    /// Retention, privacy, and tier settings applied as they are for a new capture.
    /// `retentionPolicy` is the single source of truth for `sensitiveLifetime`.
    public struct Configuration: Sendable, Equatable {
        public var retentionPolicy: RetentionPolicy
        public var detectSecrets: Bool
        public var tier: UserTier

        public var sensitiveLifetime: TimeInterval {
            get { retentionPolicy.sensitiveLifetime }
            set { retentionPolicy.sensitiveLifetime = newValue }
        }

        public init(
            sensitiveLifetime: TimeInterval? = nil,
            detectSecrets: Bool = true,
            retentionPolicy: RetentionPolicy = RetentionPolicy(),
            tier: UserTier = .pro
        ) {
            var policy = retentionPolicy
            if let sensitiveLifetime {
                policy.sensitiveLifetime = sensitiveLifetime
            }
            self.retentionPolicy = policy
            self.detectSecrets = detectSecrets
            self.tier = tier
        }
    }

    /// Content-free outcome of the dry run shown before any destination write.
    public struct Preview: Sendable, Equatable {
        public var sourceName: String
        public var totalCount: Int
        public var readyCount: Int
        public var duplicateCount: Int
        public var unsupportedCount: Int
        public var protectedCount: Int
        public var pinnedCount: Int
        public var exceedsFreePinLimit: Bool

        public init(
            sourceName: String,
            totalCount: Int,
            readyCount: Int,
            duplicateCount: Int,
            unsupportedCount: Int,
            protectedCount: Int,
            pinnedCount: Int = 0,
            exceedsFreePinLimit: Bool = false
        ) {
            self.sourceName = sourceName
            self.totalCount = totalCount
            self.readyCount = readyCount
            self.duplicateCount = duplicateCount
            self.unsupportedCount = unsupportedCount
            self.protectedCount = protectedCount
            self.pinnedCount = pinnedCount
            self.exceedsFreePinLimit = exceedsFreePinLimit
        }
    }

    /// Opaque approved plan retained in memory between review and confirmation.
    /// Only its content-free preview is public; candidate text never reaches UI.
    public struct Plan: Sendable {
        public let preview: Preview
        fileprivate let records: [ClipImportBatchItem]
        fileprivate let protectedIDs: Set<UUID>
    }

    /// Content-free final result shown after the atomic commit.
    public struct Summary: Sendable, Equatable {
        public var importedCount: Int
        public var skippedDuplicates: Int
        public var unsupportedCount: Int
        public var protectedCount: Int
        public var pinnedCount: Int

        public init(
            importedCount: Int,
            skippedDuplicates: Int,
            unsupportedCount: Int,
            protectedCount: Int,
            pinnedCount: Int = 0
        ) {
            self.importedCount = importedCount
            self.skippedDuplicates = skippedDuplicates
            self.unsupportedCount = unsupportedCount
            self.protectedCount = protectedCount
            self.pinnedCount = pinnedCount
        }
    }

    private let classifier: RuleClassifier
    private let detector: SensitiveDataDetector

    public init(
        classifier: RuleClassifier = RuleClassifier(),
        detector: SensitiveDataDetector = SensitiveDataDetector()
    ) {
        self.classifier = classifier
        self.detector = detector
    }

    /// Decodes a source while holding its sandbox security scope. CSV bytes are
    /// read off the main actor; Maccy's database is opened read-only by the
    /// engine parser. Errors remain stable and content-free.
    public func load(_ source: Source) async throws -> ClipImporter.Document {
        let url: URL
        switch source {
        case .csv(let sourceURL), .maccy(let sourceURL): url = sourceURL
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        switch source {
        case .csv(let url):
            let data: Data
            do {
                try Task.checkCancellation()
                data = try await Task.detached(priority: .userInitiated) {
                    try Data(contentsOf: url, options: .mappedIfSafe)
                }.value
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ClipImporter.ImportError.unreadable(.cannotOpenCSVFile)
            }
            try Task.checkCancellation()
            return try ClipImporter.readCSV(data)
        case .maccy(let url):
            return try await ClipImporter.readMaccy(databaseAt: url)
        }
    }

    /// Applies the same classifier and content-sensitive ingestion policy as
    /// capture, then compares hashes without loading destination content. A
    /// sensitive source title protects the foreign metadata without changing
    /// ordinary content retention or presentation. Source titles, pin flags, and
    /// historical copy dates are discarded for protected/sensitive rows so
    /// foreign metadata cannot leak, permanently retain, or prematurely expire
    /// secret material. All non-protected imported pins are grandfathered even
    /// above `PinLimits.freeMaxPins` on Free.
    public func preview(
        _ document: ClipImporter.Document,
        sourceName: String,
        configuration: Configuration,
        store: any ClipImporting,
        now: Date = .now
    ) async throws -> Plan {
        var prepared: [ClipImportBatchItem] = []
        var protectedCandidateIDs: Set<UUID> = []
        prepared.reserveCapacity(document.candidates.count)

        for candidate in document.candidates {
            try Task.checkCancellation()
            guard
                let preparedCandidate = prepareCandidate(
                    candidate, configuration: configuration, now: now)
            else { continue }
            if preparedCandidate.isProtected {
                protectedCandidateIDs.insert(preparedCandidate.record.item.id)
            }
            prepared.append(preparedCandidate.record)
        }

        let proposedHashes = Set(prepared.map(\.item.contentHash))
        var seenHashes = try await store.existingImportContentHashes(proposedHashes)
        let existingPins = try await store.pinnedCount()
        var ready: [ClipImportBatchItem] = []
        var duplicates = 0
        var protectedIDs: Set<UUID> = []
        ready.reserveCapacity(prepared.count)
        for record in prepared {
            if seenHashes.insert(record.item.contentHash).inserted {
                ready.append(record)
                if protectedCandidateIDs.contains(record.item.id) {
                    protectedIDs.insert(record.item.id)
                }
            } else {
                duplicates += 1
            }
        }

        let pinnedCount = ready.count(where: \.item.isPinned)
        let exceedsFreePinLimit =
            configuration.tier == .free
            && pinnedCount > 0
            && existingPins + pinnedCount >= PinLimits.freeMaxPins

        let preview = Preview(
            sourceName: sourceName,
            totalCount: document.candidates.count + document.unsupportedCount,
            readyCount: ready.count,
            duplicateCount: duplicates,
            unsupportedCount: document.unsupportedCount,
            protectedCount: protectedIDs.count,
            pinnedCount: pinnedCount,
            exceedsFreePinLimit: exceedsFreePinLimit)
        return Plan(preview: preview, records: ready, protectedIDs: protectedIDs)
    }

    private func prepareCandidate(
        _ candidate: ClipImporter.Candidate,
        configuration: Configuration,
        now: Date
    ) -> (record: ClipImportBatchItem, isProtected: Bool)? {
        let capture = PasteboardCapture(text: candidate.text)
        // No device provenance: the source manager's history has unknown
        // origin (it may itself have synced rows from other devices), so
        // claiming this device's name would fabricate provenance.
        var (item, content) = ClipItemFactory.make(
            from: capture,
            classifier: classifier,
            detector: detector,
            sensitiveLifetime: configuration.sensitiveLifetime,
            detectSecrets: configuration.detectSecrets,
            sourceDeviceName: nil)

        let titleIsSensitive =
            configuration.detectSecrets
            && candidate.title.map { detector.detect($0) != nil } == true
        let isProtected =
            titleIsSensitive || item.isSensitive || item.kind.prefersMaskedPreview
        if isProtected {
            item.title = ""
            item.isPinned = false
        } else {
            item.title = candidate.title.map(Self.normalizedTitle) ?? ""
            item.isPinned = candidate.isPinned
            Self.applyRetentionSafeCopiedAt(
                candidate.copiedAt,
                to: &item,
                configuration: configuration,
                now: now)
        }
        guard case .text(let text)? = content else { return nil }
        return (ClipImportBatchItem(item: item, text: text), isProtected)
    }

    /// Commits the reviewed rows atomically and enqueues only newly inserted
    /// records after the transaction succeeds. Cancellation rolls back the
    /// store batch; duplicates discovered since preview remain untouched.
    public func execute(
        _ plan: Plan,
        store: any ClipImporting,
        syncEngine: any SyncEngine
    ) async throws -> Summary {
        let result = try await store.importTextBatch(plan.records)
        await syncEngine.enqueue(result.insertedItems)
        let insertedIDs = Set(result.insertedItems.map(\.id))
        return Summary(
            importedCount: result.insertedItems.count,
            skippedDuplicates: plan.preview.duplicateCount + result.skippedDuplicates,
            unsupportedCount: plan.preview.unsupportedCount,
            protectedCount: insertedIDs.intersection(plan.protectedIDs).count,
            pinnedCount: result.insertedItems.count(where: \.isPinned))
    }

    private static func applyRetentionSafeCopiedAt(
        _ copiedAt: Date?,
        to item: inout ClipItem,
        configuration: Configuration,
        now: Date
    ) {
        guard !item.isSensitive,
            let copiedAt,
            copiedAt.timeIntervalSinceReferenceDate.isFinite,
            copiedAt >= ClipImporter.minValidCopiedAt,
            copiedAt <= now
        else { return }

        if item.isPinned {
            item.createdAt = copiedAt
            item.updatedAt = copiedAt
            return
        }

        // Unpinned rows older than retention or Free history windows keep import
        // time so the next background pass does not silently purge or archive them.
        if let retentionCutoff = configuration.retentionPolicy.cutoff(for: item.kind, now: now),
            copiedAt <= retentionCutoff
        {
            return
        }
        if configuration.tier == .free,
            copiedAt <= now.addingTimeInterval(-FreeTierLimits.historyDays)
        {
            return
        }
        item.createdAt = copiedAt
        item.updatedAt = copiedAt
    }

    private static func normalizedTitle(_ title: String) -> String {
        String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
    }
}
