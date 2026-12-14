import Foundation

/// Content-free descriptor of a capture rejected by ``CaptureSizeLimits``.
/// Carries kind and byte counts only — never clipboard content.
public struct OversizedCapture: Error, Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case text
        case richText
        case image
    }

    public let kind: Kind
    public let byteCount: Int
    public let limitBytes: Int

    public init(kind: Kind, byteCount: Int, limitBytes: Int) {
        self.kind = kind
        self.byteCount = byteCount
        self.limitBytes = limitBytes
    }
}

/// Result of evaluating a pasteboard payload against ``CaptureSizeLimits``.
public enum CaptureSizeEvaluation: Sendable, Equatable {
    case accept(PasteboardCapture.Payload)
    case skipOversized(OversizedCapture)
}

/// Per-type capture size caps preventing runaway memory spikes, SQLite bloat,
/// and unsyncable giant captures. Rich text / HTML payloads above
/// ``maxRichPayloadBytes`` degrade to their plain-text companion when that
/// companion fits within ``maxTextBytes`` before skipping.
public struct CaptureSizeLimits: Sendable, Equatable {
    public static let defaultMaxTextBytes = 2 * 1024 * 1024
    public static let defaultMaxRichPayloadBytes = 4 * 1024 * 1024
    public static let defaultMaxImageBytes = 50 * 1024 * 1024

    public var maxTextBytes: Int
    public var maxRichPayloadBytes: Int
    public var maxImageBytes: Int

    public static let `default` = CaptureSizeLimits()
    public static let unlimited = CaptureSizeLimits(
        maxTextBytes: .max,
        maxRichPayloadBytes: .max,
        maxImageBytes: .max)

    public init(
        maxTextBytes: Int = CaptureSizeLimits.defaultMaxTextBytes,
        maxRichPayloadBytes: Int = CaptureSizeLimits.defaultMaxRichPayloadBytes,
        maxImageBytes: Int = CaptureSizeLimits.defaultMaxImageBytes
    ) {
        self.maxTextBytes = max(0, maxTextBytes)
        self.maxRichPayloadBytes = max(0, maxRichPayloadBytes)
        self.maxImageBytes = max(0, maxImageBytes)
    }

    private static let blankCompanionCharacters =
        CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FFFC}"))

    private static func hasUsablePlainCompanion(_ plain: String?) -> String? {
        guard let plain,
            !plain.trimmingCharacters(in: blankCompanionCharacters).isEmpty
        else { return nil }
        return plain
    }

    public func evaluate(_ payload: PasteboardCapture.Payload) -> CaptureSizeEvaluation {
        switch payload {
        case .text(let text):
            let bytes = text.utf8.count
            return bytes <= maxTextBytes
                ? .accept(payload)
                : .skipOversized(
                    OversizedCapture(kind: .text, byteCount: bytes, limitBytes: maxTextBytes))
        case .richText(let rtf, let plain):
            return evaluateRich(
                richBytes: rtf.count, persistedText: plain, plainCompanion: plain,
                original: payload)
        case .html(let source, let plain):
            return evaluateRich(
                richBytes: source.utf8.count, persistedText: plain ?? source,
                plainCompanion: plain, original: payload)
        case .image(let data, _):
            return data.count <= maxImageBytes
                ? .accept(payload)
                : .skipOversized(
                    OversizedCapture(
                        kind: .image, byteCount: data.count, limitBytes: maxImageBytes))
        case .fileReferences:
            return .accept(payload)
        }
    }

    private func evaluateRich(
        richBytes: Int,
        persistedText: String?,
        plainCompanion: String?,
        original: PasteboardCapture.Payload
    ) -> CaptureSizeEvaluation {
        if richBytes <= maxRichPayloadBytes {
            if let persistedText, persistedText.utf8.count > maxTextBytes {
                return .skipOversized(
                    OversizedCapture(
                        kind: .text, byteCount: persistedText.utf8.count,
                        limitBytes: maxTextBytes))
            }
            return .accept(original)
        }
        if let usable = Self.hasUsablePlainCompanion(plainCompanion),
            usable.utf8.count <= maxTextBytes
        {
            return .accept(.text(usable))
        }
        return .skipOversized(
            OversizedCapture(
                kind: .richText, byteCount: richBytes, limitBytes: maxRichPayloadBytes))
    }
}
