import Foundation
import Testing

@testable import GanchoAI

@Suite("PII redactor — deterministic on-device redaction")
struct PIIRedactorTests {
    @Test("Redacts an email, preserving the surrounding text")
    func email() {
        #expect(
            PIIRedactor.redact("Email me at john@example.com please")
                == "Email me at [email] please")
    }

    @Test("Redacts a phone number")
    func phone() {
        let out = PIIRedactor.redact("Call me at (415) 555-0123 tomorrow")
        #expect(out.contains("[phone]"))
        #expect(!out.contains("555-0123"))
        #expect(out.hasPrefix("Call me at "))
        #expect(out.hasSuffix(" tomorrow"))
    }

    @Test("Redacts a US SSN")
    func ssn() {
        let out = PIIRedactor.redact("SSN 123-45-6789 on file")
        #expect(!out.contains("123-45-6789"))
        #expect(out.contains("[ssn]"))
    }

    @Test("Redacts a Luhn-valid card number with separators")
    func card() {
        let out = PIIRedactor.redact("Card 4111 1111 1111 1111 expires soon")
        #expect(!out.contains("4111"))
        #expect(out.contains("[card]"))
        #expect(out.hasPrefix("Card "))
    }

    @Test("A digit run that fails the Luhn check is left alone")
    func nonLuhnDigitsKept() {
        // 16 digits, not Luhn-valid → not a card, and too long to be a phone.
        #expect(
            PIIRedactor.redact("Order 1234567812345678 shipped") == "Order 1234567812345678 shipped"
        )
    }

    @Test("Text with no PII is returned byte-for-byte")
    func cleanTextUntouched() {
        let clean = "All systems nominal; latency well under budget."
        #expect(PIIRedactor.redact(clean) == clean)
    }

    @Test("Several PII spans in one string are all redacted, text between preserved")
    func multiplePII() {
        let out = PIIRedactor.redact("Reach me at jane@acme.io or 415-555-0123.")
        #expect(out == "Reach me at [email] or [phone].")
    }

    @Test("Empty input stays empty")
    func empty() {
        #expect(PIIRedactor.redact("").isEmpty)
    }

    @Test("A personal name is redacted")
    func personalName() {
        let out = PIIRedactor.redact("My manager Barack Obama approved the request.")
        #expect(out.contains("[name]"))
        #expect(!out.contains("Obama"))
    }

    @Test("Redacts SSNs and cards split by invisible or soft-hyphen scalars")
    func obfuscatedSSNAndCard() {
        for scalar in ["\u{200B}", "\u{200D}", "\u{00AD}"] {
            let ssn = PIIRedactor.redact("SSN 123\(scalar)-45-6789 on file")
            #expect(ssn == "SSN [ssn] on file")

            let card = PIIRedactor.redact("Card 4111\(scalar) 1111 1111 1111 ok")
            #expect(card == "Card [card] ok")
        }
    }

    @Test("Overlapping phone match before an obfuscated card leaks no trailing digits")
    func overlappingPhoneAndCard() {
        let out = PIIRedactor.redact("415-555-0123 ext 4111\u{200B} 1111 1111 1111 done")
        #expect(out == "[phone] done")
    }

    @Test(
        "Redacts personal data split by or glued to an invisible scalar",
        arguments: [
            ("mail jane\u{200B}.doe@example.com now", "mail [email] now"),
            ("mail jane.doe\u{200B}@example.com now", "mail [email] now"),
            ("call 415\u{200B}-555-0123 now", "call [phone] now"),
            ("Card\u{200B}4111\u{200B} 1111 1111 1111 ok", "Card\u{200B}[card] ok"),
            ("Card 4111 1111 1111 1111\u{200B}12/27 ok", "Card [card]\u{200B}12/27 ok"),
            ("SSN\u{200B}123\u{200B}-45-6789 ok", "SSN\u{200B}[ssn] ok"),
            ("SSN 123-45-6789\u{200B}issued", "SSN [ssn]\u{200B}issued"),
            ("SSN 123\u{7F}-45-6789 ok", "SSN [ssn] ok")
        ])
    func invisibleScalars(text: String, expected: String) {
        #expect(PIIRedactor.redact(text) == expected)
    }

    @Test(
        "Redacts a card next to other digits and leaves keycap lists alone",
        arguments: [
            ("Card 4111\u{200B} 1111 1111 1111\u{200B}12/27", "Card [card]\u{200B}12/27"),
            ("Ref 2026\u{200B}4111 1111\u{200B} 1111 1111 ok", "Ref 2026\u{200B}[card] ok"),
            ("1️⃣ 800 2️⃣ 555 3️⃣ 1234", "1️⃣ 800 2️⃣ 555 3️⃣ 1234"),
            ("Top 3️⃣ 2024 2025 2026", "Top 3️⃣ [phone]"),
            ("Ref 12\u{200B}9999 9999 9999 9995 ok", "Ref 12\u{200B}[card] ok")
        ])
    func cardsAndKeycaps(text: String, expected: String) {
        #expect(PIIRedactor.redact(text) == expected)
    }
}
