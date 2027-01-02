import Foundation
import NaturalLanguage

/// Deterministic, on-device PII redaction for the "Redact PII" Smart Paste
/// action: replace personal-data spans — emails, phone numbers, postal
/// addresses, personal names, US SSNs, and card numbers — with bracketed
/// placeholders, leaving everything else byte-for-byte intact.
///
/// Deterministic on purpose. A redactor is a security tool: it must be reliable
/// and unit-testable, and it must NOT paraphrase the surrounding text the way a
/// generative rewrite would — you want the log or snippet untouched except for
/// the PII. Detection leans on the same on-device primitives the rest of the
/// app uses (`NSDataDetector`, `NLTagger`, the shared `Luhn` check). Zero network.
public enum PIIRedactor {
    private struct Span {
        let range: NSRange
        let placeholder: String
    }

    /// Returns `text` with every detected PII span replaced by a typed
    /// placeholder. Over-redaction is the safe failure mode, so detectors lean
    /// inclusive (e.g. any Luhn-valid 13–19 digit run is treated as a card).
    public static func redact(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        let spans = JoiningScalars.readings(of: text).flatMap { reading -> [Span] in
            // Without their marks, numbered keycap emoji read as phone digits.
            let skipsPhones = reading.isStripped && text.unicodeScalars.contains("\u{20E3}")
            return Self.spans(in: reading)
                .filter { !skipsPhones || $0.placeholder != "[phone]" }
                .map {
                    Span(range: reading.rawRange(for: $0.range), placeholder: $0.placeholder)
                }
        }
        return apply(spans, to: text as NSString)
    }

    private static func spans(in reading: JoiningScalars.Reading) -> [Span] {
        let text = reading.text
        // Structured numbers first, so an SSN/card label wins an exact-overlap
        // tie against NSDataDetector's looser phone match.
        var spans = structuredNumbers(in: reading)

        // Emails (mailto links), phone numbers, postal addresses.
        if let detector = try? NSDataDetector(
            types: NSTextCheckingResult.CheckingType([.phoneNumber, .address, .link]).rawValue)
        {
            detector.enumerateMatches(
                in: text, range: NSRange(location: 0, length: text.utf16.count)
            ) { match, _, _ in
                guard let match else { return }
                switch match.resultType {
                case .phoneNumber: spans.append(Span(range: match.range, placeholder: "[phone]"))
                case .address: spans.append(Span(range: match.range, placeholder: "[address]"))
                case .link where match.url?.scheme == "mailto":
                    spans.append(Span(range: match.range, placeholder: "[email]"))
                default: break
                }
            }
        }

        // Personal names (joined into whole names); places/orgs are left alone
        // to avoid mangling ordinary prose.
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        tagger.enumerateTags(
            in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType,
            options: [.omitPunctuation, .omitWhitespace, .joinNames]
        ) { tag, range in
            if tag == .personalName {
                spans.append(Span(range: NSRange(range, in: text), placeholder: "[name]"))
            }
            return true
        }

        return spans
    }

    /// Replace accepted spans left-to-right; one that overlaps a span already
    /// taken adds no placeholder. Earlier-inserted spans win an exact-position
    /// tie, which is why the structured-number detectors run first.
    private static func apply(_ spans: [Span], to ns: NSString) -> String {
        guard !spans.isEmpty else { return ns as String }
        let ordered = spans.enumerated().sorted { lhs, rhs in
            let left = lhs.element
            let right = rhs.element
            if left.range.location != right.range.location {
                return left.range.location < right.range.location
            }
            if left.range.length != right.range.length {
                return left.range.length > right.range.length
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
        var result = ""
        var cursor = 0
        for span in ordered {
            let end = NSMaxRange(span.range)
            guard span.range.location >= cursor else {
                // The tail of an overlapping span is personal data too.
                cursor = max(cursor, end)
                continue
            }
            if span.range.location > cursor {
                result += ns.substring(
                    with: NSRange(location: cursor, length: span.range.location - cursor))
            }
            result += span.placeholder
            cursor = end
        }
        if cursor < ns.length { result += ns.substring(from: cursor) }
        return result
    }

    private static let ssnPattern = TokenPattern(#"\b\d{3}-\d{2}-\d{4}\b"#)
    private static let cardPattern = TokenPattern(#"\b\d(?:[ -]?\d){12,18}\b"#)

    /// SSNs and Luhn-valid card runs.
    private static func structuredNumbers(in reading: JoiningScalars.Reading) -> [Span] {
        let source = reading.text as NSString
        let ssns = reading.matches(of: ssnPattern)
            .map { Span(range: $0.range, placeholder: "[ssn]") }
        // Any Luhn-valid run, then real card numbers next to other digits.
        let cards =
            reading.matches(of: cardPattern) {
                Luhn.validates(source.substring(with: $0.range).filter(\.isNumber))
            }.map(\.range) + reading.cards(longest: true).map(\.range)
        return ssns + cards.map { Span(range: $0, placeholder: "[card]") }
    }
}
