import Foundation
import GanchoAI
import GanchoKit

/// Shared durable workflow for marking a false-positive sensitive clip as
/// "Not a secret": reclassifies it, clears `isSensitive`/`expiresAt`, enqueues
/// it for sync, and records a content-free exception hash so future copies of
/// the same text or triggering fragment stay clean.
public struct ClipSecretDemotionController: Sendable {
    public enum Outcome: Sendable, Equatable {
        case demoted(ClipItem, content: ClipContent?, exception: SecretDetectionException)
        case alreadyNotSensitive
        case clipUnavailable
        case failed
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

    /// Identifies the detector category that currently matches a sensitive
    /// clip, without exposing any clip content. Returns nil when the clip is
    /// unavailable, non-text, or no longer matches any rule (for example after
    /// detector rules were tightened).
    public func detectedCategory(
        for item: ClipItem,
        policy: SecretDetectionPolicy,
        store: any ClipReading
    ) async -> SensitiveDataDetector.Category? {
        guard item.isSensitive,
            case .text(let text)? = try? await store.content(for: item.id)
        else { return nil }
        return detector.detect(text, policy: policy) ?? detector.detect(text)
    }

    /// Demotes a sensitive text clip back to normal history. The exception
    /// policy and sync enqueue only happen AFTER the durable store write
    /// commits.
    public func markNotSecret<Store>(
        _ item: ClipItem,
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

            var kind = classifier.classify(text)
            if kind.prefersMaskedPreview {
                kind = .text
            }
            let canonical = ContentNormalizer.canonicalText(text, kind: kind)
            let preview = String(canonical.prefix(120))
            let contentHash = ClipItem.hash(of: canonical, kind: kind)

            let findings = detector.allFindings(canonical, policy: policy)

            guard
                let updated = try await store.markNotSensitive(
                    id: item.id,
                    kind: kind,
                    preview: preview,
                    contentHash: contentHash,
                    now: now)
            else {
                return .clipUnavailable
            }

            let exception = SecretDetectionPolicy.makeException(
                fullText: canonical,
                matchedFragments: findings.filter(\.category.allowsFragmentException)
                    .map(\.matchedFragment))
            await syncEngine.enqueue([updated])
            return .demoted(updated, content: .text(canonical), exception: exception)
        } catch {
            return .failed
        }
    }
}
