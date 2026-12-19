import Foundation
import GanchoAI
import GanchoKit

/// Shared durable workflow for marking a false-positive sensitive clip as
/// "Not a secret": reclassifies it, clears `isSensitive`/`expiresAt`, enqueues
/// it for sync, and records a keyed exception hash so future copies of the
/// same text or triggering fragment stay clean. "Mark as secret" reverses it.
public struct ClipSecretDemotionController: Sendable {
    public enum Outcome: Sendable, Equatable {
        /// `exception` is nil when the policy has no Keychain key: the clip is
        /// demoted but nothing is remembered.
        case demoted(ClipItem, content: ClipContent?, exception: SecretDetectionException?)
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

            let findings = detector.allFindings(canonical, policy: policy.exceptionsOnly)

            guard
                let updated = try await store.markNotSensitive(
                    id: item.id,
                    kind: kind,
                    contentText: canonical != text ? canonical : nil,
                    preview: preview,
                    contentHash: contentHash,
                    now: now)
            else {
                return .clipUnavailable
            }

            let exception = policy.makeException(
                fullText: canonical,
                matchedFragments: findings.filter(\.category.allowsFragmentException)
                    .map(\.matchedFragment),
                clipID: updated.id)
            await syncEngine.enqueue([updated])
            return .demoted(updated, content: .text(canonical), exception: exception)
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
}
