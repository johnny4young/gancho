import Foundation
import GanchoAI
import GanchoKit

/// Shared durable workflow for marking a false-positive sensitive clip as
/// "Not a secret": reclassifies it, clears `isSensitive`/`expiresAt`, enqueues
/// it for sync, and records keyed exception hashes (full-clip or scoped per
/// finding group). "Mark as secret" reverses full-clip demotions.
public struct ClipSecretDemotionController: Sendable {
    /// Content-free summary of one selectable finding group in a sensitive clip.
    public struct FindingSummary: Sendable, Equatable, Identifiable {
        public let id: String
        public let primaryCategory: SensitiveDataDetector.Category
        public let categories: [SensitiveDataDetector.Category]
        public let lines: [Int]
        public let allowsFragmentException: Bool

        public init(
            id: String,
            primaryCategory: SensitiveDataDetector.Category,
            categories: [SensitiveDataDetector.Category],
            lines: [Int],
            allowsFragmentException: Bool
        ) {
            self.id = id
            self.primaryCategory = primaryCategory
            self.categories = categories
            self.lines = lines
            self.allowsFragmentException = allowsFragmentException
        }
    }

    public struct DetectedSummary: Sendable, Equatable {
        public let primaryCategory: SensitiveDataDetector.Category
        public let additionalCount: Int

        public init(primaryCategory: SensitiveDataDetector.Category, additionalCount: Int) {
            self.primaryCategory = primaryCategory
            self.additionalCount = additionalCount
        }
    }

    public enum FindingsLoadResult: Sendable, Equatable {
        case loaded(summaries: [FindingSummary], contentHash: String)
        case unavailable
    }

    public enum Outcome: Sendable, Equatable {
        /// `exception` is nil when the policy has no Keychain key: the clip is
        /// demoted but nothing is remembered.
        case demoted(ClipItem, content: ClipContent?, exception: SecretDetectionException?)
        /// Partial allow kept the clip sensitive; caller applies `exception`.
        case partiallyAllowed(exception: SecretDetectionException, remainingCount: Int)
        case requiresFullClipSelection
        case keyUnavailableForPartialAllow
        case findingsChanged
        case noSelection
        case alreadyNotSensitive
        case clipUnavailable
        case failed
    }

    private struct DemotionRequest {
        let authoritative: ClipItem
        let rawText: String
        let scan: ScannedClip
        let policy: SecretDetectionPolicy
        let now: Date
    }

    private struct ScannedClip {
        let kind: ClipContentKind
        let canonical: String
        let contentHash: String
        let groups: [SensitiveDataDetector.FindingGroup]
        let summaries: [FindingSummary]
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

    /// Identifies the first detector category that currently matches a sensitive
    /// clip, without exposing any clip content.
    public func detectedCategory(
        for item: ClipItem,
        policy: SecretDetectionPolicy,
        store: any ClipReading
    ) async -> SensitiveDataDetector.Category? {
        await detectedSummary(for: item, policy: policy, store: store)?.primaryCategory
    }

    /// Identifies the first detector category and how many additional finding
    /// groups remain un-allowed in this clip (content-free).
    public func detectedSummary(
        for item: ClipItem,
        policy: SecretDetectionPolicy,
        store: any ClipReading
    ) async -> DetectedSummary? {
        guard item.isSensitive,
            case .text(let text)? = try? await store.content(for: item.id)
        else { return nil }
        let summaries = scanGroups(forText: text, policy: policy).summaries
        guard let first = summaries.first else { return nil }
        return DetectedSummary(
            primaryCategory: first.primaryCategory,
            additionalCount: max(0, summaries.count - 1))
    }

    /// Loads content-free finding summaries and the canonical content hash used
    /// to guard confirmation against concurrent edits or unreadable clips.
    public func findingSummaries(
        for item: ClipItem,
        policy: SecretDetectionPolicy,
        store: any ClipReading
    ) async -> FindingsLoadResult {
        do {
            guard let authoritative = try await store.item(id: item.id),
                authoritative.isSensitive,
                case .text(let text)? = try await store.content(for: item.id)
            else { return .unavailable }
            let scan = scanGroups(forText: text, policy: policy)
            return .loaded(summaries: scan.summaries, contentHash: scan.contentHash)
        } catch {
            return .unavailable
        }
    }

    /// Allows the selected finding groups, demoting the clip only when all
    /// currently detected groups are selected (or zero remain).
    public func markNotSecret<Store>(
        _ item: ClipItem,
        selectedGroupIDs: Set<String>,
        expectedContentHash: String,
        policy: SecretDetectionPolicy,
        store: Store,
        syncEngine: any SyncEngine,
        now: Date = .now
    ) async -> Outcome where Store: ClipReading & ClipSensitivityMutating {
        do {
            guard let authoritative = try await store.item(id: item.id) else {
                return .clipUnavailable
            }
            guard authoritative.isSensitive else {
                return .alreadyNotSensitive
            }
            guard case .text(let text)? = try await store.content(for: item.id) else {
                return .clipUnavailable
            }

            let scan = scanGroups(forText: text, policy: policy)
            guard scan.contentHash == expectedContentHash else { return .findingsChanged }
            let allIDs = Set(scan.summaries.map(\.id))
            guard selectedGroupIDs.isSubset(of: allIDs) else { return .findingsChanged }

            if allIDs.isEmpty || selectedGroupIDs == allIDs {
                let request = DemotionRequest(
                    authoritative: authoritative,
                    rawText: text,
                    scan: scan,
                    policy: policy,
                    now: now)
                return try await demoteFullClip(request, store: store, syncEngine: syncEngine)
            }
            guard !selectedGroupIDs.isEmpty else { return .noSelection }
            return allowPartialGroups(
                clipID: authoritative.id,
                selectedGroupIDs: selectedGroupIDs,
                scan: scan,
                policy: policy)
        } catch {
            return .failed
        }
    }

    public enum RevertOutcome: Sendable, Equatable {
        /// `text` lets the caller revoke the exception keyed by the clip text.
        case marked(ClipItem, text: String)
        case alreadySensitive
        case clipUnavailable
        case failed
    }

    /// Makes a clip secret again ("Mark as secret"): masked, expiring after
    /// `sensitiveLifetime`, and removed from iCloud if it was synced. The caller
    /// revokes the exception with the returned text.
    public func markSecret<Store>(
        _ item: ClipItem,
        policy: SecretDetectionPolicy,
        store: Store,
        syncEngine: any SyncEngine,
        sensitiveLifetime: TimeInterval,
        now: Date = .now
    ) async -> RevertOutcome where Store: ClipReading & ClipSensitivityMutating {
        do {
            guard let authoritative = try await store.item(id: item.id) else {
                return .clipUnavailable
            }
            guard !authoritative.isSensitive else { return .alreadySensitive }
            guard case .text(let text)? = try await store.content(for: item.id) else {
                return .clipUnavailable
            }
            var unexcepted = policy
            unexcepted.revoke(clipID: item.id, fullText: text)
            // The user's word decides, even when no rule matches the text anymore.
            let finding = detector.detect(text, policy: unexcepted) ?? detector.detect(text)
            guard
                let (updated, retracted) = try await store.markSensitive(
                    id: item.id, kind: finding == .creditCard ? .creditCard : .secret,
                    preview: SensitiveMasking.maskedPreview(for: text),
                    expiresAt: now.addingTimeInterval(sensitiveLifetime), now: now)
            else {
                return .clipUnavailable
            }
            if retracted { await syncEngine.enqueueDeletion(ids: [updated.id]) }
            return .marked(updated, text: text)
        } catch {
            return .failed
        }
    }

    private func scanGroups(forText text: String, policy: SecretDetectionPolicy) -> ScannedClip {
        var kind = classifier.classify(text)
        if kind.prefersMaskedPreview {
            kind = .text
        }
        let canonical = ContentNormalizer.canonicalText(text, kind: kind)
        let contentHash = ClipItem.hash(of: canonical, kind: kind)
        let groups = detector.findingGroups(canonical, policy: policy.exceptionsOnly)
        let summaries = groups.map(Self.summary(for:))
        return ScannedClip(
            kind: kind, canonical: canonical, contentHash: contentHash,
            groups: groups, summaries: summaries)
    }

    private static func summary(for group: SensitiveDataDetector.FindingGroup) -> FindingSummary {
        let offsets = group.spanOffsets
            .map { "\($0.lowerBound)-\($0.upperBound)" }
            .joined(separator: ",")
        let id = "\(group.primaryCategory.rawValue):\(offsets)"
        return FindingSummary(
            id: id,
            primaryCategory: group.primaryCategory,
            categories: group.categories,
            lines: group.lines,
            allowsFragmentException: group.allowsFragmentException)
    }

    private func demoteFullClip<Store>(
        _ request: DemotionRequest,
        store: Store,
        syncEngine: any SyncEngine
    ) async throws -> Outcome where Store: ClipReading & ClipSensitivityMutating {
        let preview = String(request.scan.canonical.prefix(120))
        guard
            let updated = try await store.markNotSensitive(
                id: request.authoritative.id,
                kind: request.scan.kind,
                contentText: request.scan.canonical != request.rawText
                    ? request.scan.canonical : nil,
                preview: preview,
                contentHash: request.scan.contentHash,
                now: request.now)
        else {
            return .clipUnavailable
        }

        let fragments = request.scan.groups.filter(\.allowsFragmentException).flatMap(\.fragments)
        let exception = request.policy.makeException(
            fullText: request.scan.canonical,
            matchedFragments: fragments,
            clipID: updated.id,
            allowsFullText: true)
        await syncEngine.enqueue([updated])
        return .demoted(updated, content: .text(request.scan.canonical), exception: exception)
    }

    private func allowPartialGroups(
        clipID: UUID,
        selectedGroupIDs: Set<String>,
        scan: ScannedClip,
        policy: SecretDetectionPolicy
    ) -> Outcome {
        let selectedGroups = zip(scan.summaries, scan.groups).compactMap { pair in
            selectedGroupIDs.contains(pair.0.id) ? pair.1 : nil
        }
        let fragments = selectedGroups.filter(\.allowsFragmentException).flatMap(\.fragments)
        guard !fragments.isEmpty else { return .requiresFullClipSelection }
        guard
            let exception = policy.makeException(
                fullText: scan.canonical,
                matchedFragments: fragments,
                clipID: clipID,
                allowsFullText: false)
        else {
            return .keyUnavailableForPartialAllow
        }
        var updatedPolicy = policy
        updatedPolicy.allow(exception)
        let remainingCount = detector.findingGroups(
            scan.canonical, policy: updatedPolicy.exceptionsOnly
        ).count
        return .partiallyAllowed(exception: exception, remainingCount: remainingCount)
    }
}
