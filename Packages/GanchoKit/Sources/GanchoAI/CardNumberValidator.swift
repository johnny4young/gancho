import Foundation

/// Shared payment-card validation (ISO/IEC 7812 IIN/BIN prefix + length +
/// Luhn checksum) used by the tier-0 classifier, the sensitive detector, and
/// model input sanitization so timestamps and generic numeric IDs stay clean.
enum CardNumberValidator {
    static func isValid(_ digits: String) -> Bool {
        guard (13...19).contains(digits.count), digits.allSatisfy(\.isNumber) else {
            return false
        }
        return matchesCardNetwork(digits) && Luhn.validates(digits)
    }

    private static func matchesCardNetwork(_ digits: String) -> Bool {
        let len = digits.count
        guard let p2 = Int(digits.prefix(2)),
            let p3 = Int(digits.prefix(3)),
            let p4 = Int(digits.prefix(4)),
            let p6 = Int(digits.prefix(6))
        else { return false }

        // Visa
        if digits.first == "4", len == 13 || len == 16 || len == 19 { return true }
        // Mastercard
        if len == 16, (51...55).contains(p2) || (2221...2720).contains(p4) { return true }
        // American Express
        if len == 15, p2 == 34 || p2 == 37 { return true }
        // Discover
        if (16...19).contains(len),
            p4 == 6011 || (644...649).contains(p3) || p2 == 65
                || (622126...622925).contains(p6)
        {
            return true
        }
        // Diners Club
        if (14...19).contains(len),
            (300...305).contains(p3) || p4 == 3095 || p2 == 36 || p2 == 38 || p2 == 39
        {
            return true
        }
        // JCB
        if (16...19).contains(len), (3528...3589).contains(p4) { return true }
        // UnionPay
        if (16...19).contains(len), p2 == 62 { return true }
        // Mir, RuPay/Hipercard (60, 81, 82), Hipercard 3841, Elo 636297/636368, Troy
        if (16...19).contains(len),
            (2200...2204).contains(p4) || p2 == 60 || p2 == 81 || p2 == 82 || p4 == 3841
                || p6 == 636297 || p6 == 636368 || p4 == 9792
        {
            return true
        }
        // Maestro
        if (13...19).contains(len),
            p2 == 50 || (56...58).contains(p2) || p4 == 6304 || p2 == 67
        {
            return true
        }
        return false
    }
}

extension JoiningScalars.Reading {
    /// Card numbers in the text, at most one from each start. A card may start and
    /// end at a separator or a dropped scalar, so an expiry, a CVV or an order
    /// number next to it cannot hide it.
    func cards(longest: Bool) -> [(range: NSRange, digits: String)] {
        let units = Array(text.utf16)
        var cards: [(range: NSRange, digits: String)] = []
        var index = 0
        while index < units.count {
            if let card = card(at: index, in: units, longest: longest) {
                cards.append(card)
                index = NSMaxRange(card.range)
            } else {
                index += 1
            }
        }
        return cards
    }

    private func card(
        at start: Int, in units: [unichar], longest: Bool
    ) -> (range: NSRange, digits: String)? {
        func isDigit(_ index: Int) -> Bool {
            units.indices.contains(index) && (0x30...0x39).contains(units[index])
        }
        func isSeparator(_ index: Int) -> Bool {
            units.indices.contains(index) && (units[index] == 0x20 || units[index] == 0x2D)
        }
        func isUnderscore(_ index: Int) -> Bool {
            units.indices.contains(index) && units[index] == 0x5F
        }
        // `A1 4111…`: the digits before the separator end a word, not a run.
        func endsWord(_ index: Int) -> Bool {
            var first = index
            while isDigit(first - 1) { first -= 1 }
            guard first > 0, let before = Unicode.Scalar(units[first - 1]) else { return false }
            return before == "_" || before.properties.isAlphabetic
        }
        guard isDigit(start) else { return nil }
        let continuesRun =
            isSeparator(start - 1) && isDigit(start - 2) && !endsWord(start - 2)
        let opensRun = !continuesRun && !isDigit(start - 1) && !isUnderscore(start - 1)
        // Past the start of a run, only groups of 3 to 6 digits look like a card.
        let needsCardGroups = !opensRun && !isGap(start)
        guard opensRun || continuesRun || isGap(start) else { return nil }

        var digits = ""
        // Luhn sums with the last digit plain and doubled, to reject a span cheaply.
        var sums = (plain: 0, doubled: 0)
        var group = 0
        var isGrouped = false
        var found: (range: NSRange, digits: String)?
        var index = start
        while true {
            if isDigit(index), digits.count < 19 {
                let digit = Int(units[index]) - 0x30
                sums = (sums.doubled + digit, sums.plain + digit * 2 - (digit > 4 ? 9 : 0))
                digits.unicodeScalars.append(Unicode.Scalar(UInt8(units[index])))
                group += 1
                index += 1
            } else if isSeparator(index), isDigit(index + 1) {
                if needsCardGroups, !(3...6).contains(group) { break }
                isGrouped = true
                group = 0
                index += 1
                continue
            } else {
                break
            }
            let canEnd = isGap(index) || !isDigit(index) && !isUnderscore(index)
            guard canEnd, digits.count >= 13, sums.plain.isMultiple(of: 10),
                !needsCardGroups || !isGrouped || (3...6).contains(group),
                CardNumberValidator.isValid(digits)
            else { continue }
            found = (NSRange(location: start, length: index - start), digits)
            if !longest { break }
        }
        return found
    }
}

/// Shared Luhn checksum (cards) — used by `CardNumberValidator`.
enum Luhn {
    static func validates(_ digits: String) -> Bool {
        guard digits.allSatisfy(\.isNumber), !digits.isEmpty else { return false }
        var sum = 0
        for (offset, character) in digits.reversed().enumerated() {
            var digit = character.wholeNumberValue ?? 0
            if offset % 2 == 1 {
                digit *= 2
                if digit > 9 { digit -= 9 }
            }
            sum += digit
        }
        return sum.isMultiple(of: 10)
    }
}
