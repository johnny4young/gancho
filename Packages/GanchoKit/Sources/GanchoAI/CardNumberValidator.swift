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
