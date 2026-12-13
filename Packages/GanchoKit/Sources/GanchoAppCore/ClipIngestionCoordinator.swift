import ClipboardCore
import Foundation
import GanchoAI
import GanchoKit

/// Owns the platform-neutral capture workflow shared by the macOS and iOS
/// composition roots: payload mapping, persistence/deduplication, initial sync
/// enqueue, enrichment policy, enrichment IO, and the follow-up sync enqueue.
///
/// Platform shells retain only their mechanical effects: telemetry, list/widget
/// refresh, transient feedback, Live Activity presentation, and the macOS free
/// title-taste counter. The coordinator imports no UI, telemetry, or transport.
public struct ClipIngestionCoordinator: Sendable {
    /// Per-type byte ceilings enforced before ingestion writes to SQLite.
    public struct CaptureSizeLimits: Sendable, Equatable {
        public static let defaultMaxTextBytes = 2 * 1024 * 1024
        public static let defaultMaxRichTextBytes = 4 * 1024 * 1024
        public static let defaultMaxImageBytes = 50 * 1024 * 1024

        public var maxTextBytes: Int
        public var maxRichTextBytes: Int
        public var maxImageBytes: Int

        public static let defaultLimits = CaptureSizeLimits()

        public init(
            maxTextBytes: Int = defaultMaxTextBytes,
            maxRichTextBytes: Int = defaultMaxRichTextBytes,
            maxImageBytes: Int = defaultMaxImageBytes
        ) {
            self.maxTextBytes = maxTextBytes
            self.maxRichTextBytes = maxRichTextBytes
            self.maxImageBytes = maxImageBytes
        }

        /// Returns a payload within the size caps (degrading oversized RTF/HTML
        /// to its plain-text companion when that companion fits) or the
        /// `(byteCount, limit)` violation when the payload must be rejected.
        public func fit(
            _ payload: PasteboardCapture.Payload
        ) -> Result<PasteboardCapture.Payload, IngestionError> {
            switch payload {
            case .text(let text):
                let bytes = text.utf8.count
                return bytes > maxTextBytes
                    ? .failure(.payloadExceedsSizeLimit(byteCount: bytes, limit: maxTextBytes))
                    : .success(payload)
            case .richText(let rtf, let plainText):
                return fitRichPayload(
                    richBytes: rtf.count, plainText: plainText, original: payload)
            case .html(let source, let plainText):
                return fitRichPayload(
                    richBytes: source.utf8.count, plainText: plainText, original: payload)
            case .image(let data, _):
                let bytes = data.count
                return bytes > maxImageBytes
                    ? .failure(.payloadExceedsSizeLimit(byteCount: bytes, limit: maxImageBytes))
                    : .success(payload)
            case .fileReferences(let urls):
                let bytes = urls.map(\.path).joined(separator: "\n").utf8.count
                return bytes > maxTextBytes
                    ? .failure(.payloadExceedsSizeLimit(byteCount: bytes, limit: maxTextBytes))
                    : .success(payload)
            }
        }

        private func fitRichPayload(
            richBytes: Int,
            plainText: String?,
            original: PasteboardCapture.Payload
        ) -> Result<PasteboardCapture.Payload, IngestionError> {
            let plainBytes = plainText?.utf8.count ?? 0
            if richBytes <= maxRichTextBytes {
                if plainBytes > maxTextBytes {
                    return .failure(
                        .payloadExceedsSizeLimit(byteCount: plainBytes, limit: maxTextBytes))
                }
                return .success(original)
            }
            // Degrade oversized RTF/HTML (e.g., inline data-URI images) to its
            // plain-text companion when that companion is non-empty and fits.
            if let plainText, !plainText.isEmpty, plainBytes <= maxTextBytes {
                return .success(.text(plainText))
            }
            return .failure(
                .payloadExceedsSizeLimit(byteCount: richBytes, limit: maxRichTextBytes))
        }
    }

    public enum IngestionError: Error, Sendable, Equatable {
        case payloadExceedsSizeLimit(byteCount: Int, limit: Int)
    }

    public struct Configuration: Sendable {
        public var sensitiveLifetime: TimeInterval
        public var detectSecrets: Bool
        public var precomputedKind: ClipContentKind?
        public var tier: UserTier
        public var intelligence: IntelligencePreferences
        public var allowsFreeTitle: Bool
        /// Provenance stamped on every capture — the local device's name
        /// supplied by the platform shell, so a clip that later
        /// arrives on another device says where it was copied. Also scopes the
        /// store's dedupe key `(contentHash, sourceDeviceName)`. Nil leaves the
        /// column NULL, the pre-stamp behavior.
        public var sourceDeviceName: String?
        public var sizeLimits: CaptureSizeLimits

        public init(
            sensitiveLifetime: TimeInterval = 600,
            detectSecrets: Bool = true,
            precomputedKind: ClipContentKind? = nil,
            tier: UserTier,
            intelligence: IntelligencePreferences,
            allowsFreeTitle: Bool = false,
            sourceDeviceName: String? = nil,
            sizeLimits: CaptureSizeLimits = .defaultLimits
        ) {
            self.sensitiveLifetime = sensitiveLifetime
            self.detectSecrets = detectSecrets
            self.precomputedKind = precomputedKind
            self.tier = tier
            self.intelligence = intelligence
            self.allowsFreeTitle = allowsFreeTitle
            self.sourceDeviceName = sourceDeviceName
            self.sizeLimits = sizeLimits
        }
    }

    public struct EnrichmentDecision: Sendable, Equatable {
        public let plan: EnrichmentPlan
        public let writesTitle: Bool
        public let usesFreeTitle: Bool

        public var isEmpty: Bool { plan.isEmpty && !writesTitle }
    }

    public struct Outcome: Sendable {
        /// The durable row. On deduplication this is the existing row moved to
        /// the top, not the proposed throwaway identifier.
        public let item: ClipItem
        public let content: ClipContent?
        public let isNew: Bool
        /// Content-free size used by telemetry bucket selection in the shell.
        public let contentLength: Int
        public let enrichment: EnrichmentDecision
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

    /// Maps and persists one capture, then enqueues exactly the row returned by
    /// the store. Errors propagate so callers never present a failed write as a
    /// duplicate or enqueue a proposed row that does not exist.
    ///
    /// `didFinishInsert` fires the instant the durable insert phase ends — on
    /// success AND on failure — and exactly once per call. It exists because
    /// this method does not stop at the insert: it then awaits
    /// `syncEngine.enqueue`, which on the production adapter constructs
    /// `CKSyncEngine` on first use and awaits a `markNeedsUpload` write. A
    /// caller timing "capture to insert" that bracketed this whole call would
    /// therefore fold CloudKit setup into a capture metric. Firing on both
    /// paths is what lets a caller close an OS signpost interval here without
    /// a flag: ending one twice is misuse, and leaving it open reads as an
    /// eternal capture in Instruments.
    public func ingest(
        _ capture: PasteboardCapture,
        configuration: Configuration,
        store: any ClipIngesting,
        syncEngine: any SyncEngine,
        didFinishInsert: (@Sendable () -> Void)? = nil
    ) async throws -> Outcome {
        let effectiveCapture: PasteboardCapture
        switch configuration.sizeLimits.fit(capture.payload) {
        case .success(let fitted):
            effectiveCapture = PasteboardCapture(
                payload: fitted,
                sourceAppBundleID: capture.sourceAppBundleID,
                isFromUniversalClipboard: capture.isFromUniversalClipboard,
                capturedAt: capture.capturedAt,
                change: capture.change)
        case .failure(let error):
            didFinishInsert?()
            throw error
        }
        let (proposed, content) = ClipItemFactory.make(
            from: effectiveCapture,
            classifier: classifier,
            detector: detector,
            sensitiveLifetime: configuration.sensitiveLifetime,
            detectSecrets: configuration.detectSecrets,
            precomputedKind: configuration.precomputedKind,
            sourceDeviceName: configuration.sourceDeviceName)
        let stored: ClipItem
        do {
            stored = try await store.insert(proposed, content: content)
        } catch {
            didFinishInsert?()
            throw error
        }
        didFinishInsert?()
        await syncEngine.enqueue([stored])

        return makeOutcome(
            stored: stored, content: content, isNew: stored.id == proposed.id,
            configuration: configuration)
    }

    /// Rebuild only the best-effort enrichment plan after a receipt replay;
    /// never insert again or mutate recency. The file still holds the capture
    /// until these post-commit effects have been attempted.
    func replayOutcome(
        for stored: ClipItem, capture: PasteboardCapture, configuration: Configuration
    ) -> Outcome {
        let (_, content) = ClipItemFactory.make(
            from: capture,
            classifier: classifier,
            detector: detector,
            sensitiveLifetime: configuration.sensitiveLifetime,
            detectSecrets: configuration.detectSecrets,
            precomputedKind: configuration.precomputedKind,
            sourceDeviceName: configuration.sourceDeviceName)
        return makeOutcome(
            stored: stored, content: content, isNew: false, configuration: configuration)
    }

    private func makeOutcome(
        stored: ClipItem, content: ClipContent?, isNew: Bool, configuration: Configuration
    ) -> Outcome {
        let plan = EnrichmentPlan(
            content: content,
            kind: stored.kind,
            isSensitive: stored.isSensitive,
            hasTitle: !stored.title.isEmpty,
            isPro: configuration.tier == .pro,
            preferences: configuration.intelligence)
        let freeTitle =
            configuration.allowsFreeTitle
            && configuration.tier != .pro
            && !stored.isSensitive
            && stored.title.isEmpty
            && content?.isText == true

        return Outcome(
            item: stored,
            content: content,
            isNew: isNew,
            contentLength: Self.contentLength(content, fallback: stored.preview),
            enrichment: EnrichmentDecision(
                plan: plan,
                writesTitle: plan.runs(.title) || freeTitle,
                usesFreeTitle: freeTitle))
    }

    /// Runs the planned on-device work and pushes its persisted fruits through
    /// sync. `syncEngine` is nil when sync is disabled.
    ///
    /// The follow-up enqueue only fires for stages that write a SYNCED column:
    /// the title (including the macOS free-title taste) and OCR both set
    /// `needsUpload`. Embeddings live in `clip_embedding` and are not part of
    /// `ClipItem`'s transport representation, so an embedding-only enrichment
    /// must not schedule a CloudKit upload — otherwise the enqueue's
    /// `markNeedsUpload` would re-upload a clip whose synced content never
    /// changed.
    public func enrich(
        _ outcome: Outcome,
        store: any ClipEnriching,
        syncEngine: (any SyncEngine)?,
        onTitleWritten: @escaping @Sendable () async -> Void
    ) async {
        guard !outcome.enrichment.isEmpty else { return }
        await EnrichmentService().enrich(
            outcome.item,
            content: outcome.content,
            plan: outcome.enrichment.plan,
            writeTitle: outcome.enrichment.writesTitle,
            store: store,
            onTitleWritten: onTitleWritten)
        let wroteSyncedField =
            outcome.enrichment.writesTitle || outcome.enrichment.plan.runs(.ocr)
        if wroteSyncedField, let syncEngine {
            await syncEngine.enqueue([outcome.item])
        }
    }

    private static func contentLength(_ content: ClipContent?, fallback: String) -> Int {
        switch content {
        case .text(let text): text.count
        case .binary(let data, _): data.count
        case .fileReferences(let paths): paths.joined(separator: "\n").count
        case nil: fallback.count
        }
    }
}

extension ClipContent {
    fileprivate var isText: Bool {
        if case .text = self { return true }
        return false
    }
}
