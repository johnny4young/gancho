import ClipboardCore
import Foundation
import GanchoAI
import GanchoKit

/// Turns a captured pasteboard event into a classified, normalized,
/// sensitivity-decorated `ClipItem` plus the full `ClipContent` the store
/// persists — the single home for the capture→ClipItem mapping the macOS shell
/// used to inline in `AppModel`.
///
/// Pure and dependency-injected: the classifier, secret detector, sensitive
/// lifetime, and the intelligence `detectSecrets` toggle are all passed in, so
/// there is no `self` and no platform surface. Every payload case (image, file
/// references, rich text, and the plain-text default) maps exactly as the
/// inlined code did — same preview strings, the same `ClipItem.hash(...)`
/// inputs, the same content mapping, and the same sensitive branch that stores
/// a flagged rich clip's plain `.text` instead of its `.rtf` binary.
public enum ClipItemFactory {
    /// Default lifetime for freshly captured bare JWTs (30 minutes). Keeps
    /// Decode JWT usable locally without leaving bearer tokens in history for
    /// a full global retention window.
    public static let defaultJWTLifetime: TimeInterval = 1_800

    /// Capture payload → classified, normalized, sensitivity-decorated clip
    /// plus its full content for the store.
    ///
    /// `sourceDeviceName` is deliberately not defaulted: every caller decides
    /// its provenance. Capture passes the local device's name; a migration
    /// import passes nil (the other manager's history has unknown origin).
    public static func make(
        from capture: PasteboardCapture,
        classifier: RuleClassifier,
        detector: SensitiveDataDetector,
        sensitiveLifetime: TimeInterval,
        detectSecrets: Bool = true,
        secretPolicy: SecretDetectionPolicy = .default,
        precomputedKind: ClipContentKind? = nil,
        jwtLifetime: TimeInterval? = ClipItemFactory.defaultJWTLifetime,
        now: Date = .now,
        sourceDeviceName: String?
    ) -> (ClipItem, ClipContent?) {
        switch capture.payload {
        case .image(let data, let typeIdentifier):
            let item = ClipItem(
                kind: .image,
                preview: "Image (\(ByteSize.formatted(data.count)))",
                contentHash: ClipItem.hash(of: data, kind: .image),
                sourceAppBundleID: capture.sourceAppBundleID,
                sourceDeviceName: sourceDeviceName)
            return (item, .binary(data: data, typeIdentifier: typeIdentifier))
        case .fileReferences(let urls):
            let paths = urls.map(\.path)
            let item = ClipItem(
                kind: .fileReference,
                preview: urls.map(\.lastPathComponent).joined(separator: ", "),
                contentHash: ClipItem.hash(of: paths.joined(separator: "\n"), kind: .fileReference),
                sourceAppBundleID: capture.sourceAppBundleID,
                sourceDeviceName: sourceDeviceName)
            return (item, .fileReferences(paths))
        case .richText(let rtf, let plain):
            let text = plain ?? ""
            let item = decoratedTextItem(
                text: text, capture: capture, classifier: classifier, detector: detector,
                sensitiveLifetime: sensitiveLifetime, detectSecrets: detectSecrets,
                secretPolicy: secretPolicy, precomputedKind: precomputedKind,
                jwtLifetime: jwtLifetime, now: now,
                sourceDeviceName: sourceDeviceName)
            return (
                item,
                item.isSensitive ? .text(text) : .binary(data: rtf, typeIdentifier: "public.rtf")
            )
        default:
            let text = capture.textRepresentation ?? ""
            let item = decoratedTextItem(
                text: text, capture: capture, classifier: classifier, detector: detector,
                sensitiveLifetime: sensitiveLifetime, detectSecrets: detectSecrets,
                secretPolicy: secretPolicy, precomputedKind: precomputedKind,
                jwtLifetime: jwtLifetime, now: now,
                sourceDeviceName: sourceDeviceName)
            return (item, .text(ContentNormalizer.canonicalText(text, kind: item.kind)))
        }
    }

    private static func decoratedTextItem(
        text: String, capture: PasteboardCapture, classifier: RuleClassifier,
        detector: SensitiveDataDetector, sensitiveLifetime: TimeInterval,
        detectSecrets: Bool = true, secretPolicy: SecretDetectionPolicy = .default,
        precomputedKind: ClipContentKind? = nil,
        jwtLifetime: TimeInterval? = ClipItemFactory.defaultJWTLifetime,
        now: Date = .now,
        sourceDeviceName: String?
    ) -> ClipItem {
        var kind = precomputedKind ?? classifier.classify(text)
        var canonical = ContentNormalizer.canonicalText(text, kind: kind)
        // Cards mask whatever the capture toggle says; only the card toggle or
        // an explicit exception keeps a card-shaped ID as plain text.
        if kind == .creditCard, !secretPolicy.masksCard(canonical) {
            kind = .text
            canonical = ContentNormalizer.canonicalText(text, kind: kind)
        }
        var item = ClipItem(
            kind: kind,
            preview: String(canonical.prefix(120)),
            contentHash: ClipItem.hash(of: canonical, kind: kind),
            sourceAppBundleID: capture.sourceAppBundleID,
            sourceDeviceName: sourceDeviceName)
        // A deterministically classified masked-preview kind — the case that
        // matters is a bare JWT, which the secret detector has no category for,
        // so it is never flagged sensitive — must not store its token in the
        // clear: the history list row (and its VoiceOver label) render `preview`
        // directly with no sensitivity gate. The peek, iOS detail, and full
        // preview already mask via `ClipSafePresentation.requiresMasking`; this
        // closes the remaining raw-`preview` readers. Runs regardless of the
        // Intelligence toggle because the classifier already knows the kind,
        // and it leaves the clip NON-sensitive on purpose: a JWT is copied to
        // decode and paste, so Gancho keeps it and the "Decode JWT" action
        // still works — the token just never shows in the clear.
        if kind.prefersMaskedPreview {
            item.preview = SensitiveMasking.maskedPreview(for: canonical)
        }
        if kind == .jwt, let jwtLifetime {
            item.expiresAt = now.addingTimeInterval(jwtLifetime)
        }
        // Intelligence toggle off ⇒ skip secret detection. The password-manager
        // veto (ConcealedType, pre-read) is separate and stays.
        guard detectSecrets else { return item }
        return SensitiveIngestionPolicy.decorate(
            item, finding: detector.detect(canonical, policy: secretPolicy),
            originalText: canonical, sensitiveLifetime: sensitiveLifetime, now: now)
    }
}
