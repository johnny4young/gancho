import Foundation
import Security

/// Generates a non-identifying instance label (`"Gancho Mac · <4-base32>"`)
/// for external license activation so the user's computer name never leaves the
/// device while still letting them recognize this Mac in the customer portal.
public enum LicenseInstanceName: Sendable {
    public static let prefix = "Gancho Mac · "
    private static let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
    public static let suffixLength = 4

    public static func generate() -> String {
        var bytes = [UInt8](repeating: 0, count: suffixLength)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for index in bytes.indices {
                bytes[index] = UInt8.random(in: 0...UInt8.max, using: &rng)
            }
        }
        let suffix = String(bytes.map { alphabet[Int($0) % alphabet.count] })
        return prefix + suffix
    }

    public static func isAnonymousLabel(_ value: String) -> Bool {
        guard value.hasPrefix(prefix) else { return false }
        let suffix = value.dropFirst(prefix.count)
        guard suffix.count == suffixLength else { return false }
        return suffix.allSatisfy { alphabet.contains($0) }
    }
}

/// What Lemon Squeezy returned when this install activated a license, plus when
/// Gancho last re-confirmed it.
public struct LicenseActivationRecord: Codable, Equatable, Sendable {
    public let licenseKey: String
    public let instanceID: String
    public let activatedAt: Date
    /// The last time Lemon Squeezy confirmed the license was still valid.
    /// Offline grace is measured from here, not from `activatedAt`.
    public var lastValidatedAt: Date
    /// Anonymous instance label sent on activation (`"Gancho Mac · XXXX"`),
    /// stored so Settings → Pro can display it when releasing a seat. Nil on
    /// legacy records created before this field existed.
    public let instanceName: String?

    public init(
        licenseKey: String,
        instanceID: String,
        activatedAt: Date,
        lastValidatedAt: Date,
        instanceName: String? = nil
    ) {
        self.licenseKey = licenseKey
        self.instanceID = instanceID
        self.activatedAt = activatedAt
        self.lastValidatedAt = lastValidatedAt
        self.instanceName = instanceName
    }
}

/// What a stored activation entitles this install to right now.
public enum LicenseEntitlement: Sendable, Equatable {
    /// Confirmed by Lemon Squeezy, or within the offline grace window.
    case pro
    /// A real activation exists, but Lemon Squeezy has been unreachable for
    /// longer than the grace window, so Pro can no longer be assumed. Kept
    /// distinct from `none` so the paywall can say "reconnect to keep Pro"
    /// rather than "buy Gancho".
    case lapsed
    /// No activation on this install.
    case none
}

/// Decides, offline, what a stored activation is worth — and when to ask Lemon
/// Squeezy again.
///
/// The two windows are deliberately different. Re-validation is attempted often
/// so a revoked or refunded license stops working promptly. Grace is much
/// longer so an ordinary offline stretch — a flight, a laptop that lives on a
/// train — never takes Pro away from someone who paid.
///
/// Without a signing key there is no cryptographic barrier against a user
/// editing their own Keychain record to postpone the next check. That is
/// accepted: the exposure is one install extending its own Pro until the next
/// successful validation, whereas an embedded private key would let a single
/// extracted build mint entitlements for everyone, permanently.
public enum LicenseEntitlementPolicy: Sendable {
    /// How often Gancho asks Lemon Squeezy to confirm a license it already holds.
    public static let revalidationInterval: TimeInterval = 7 * 24 * 60 * 60
    /// How long a confirmed license keeps working with no reachable network.
    public static let offlineGrace: TimeInterval = 30 * 24 * 60 * 60

    public static func entitlement(
        for record: LicenseActivationRecord?, now: Date,
        grace: TimeInterval = offlineGrace
    ) -> LicenseEntitlement {
        guard let record else { return .none }
        // A clock pushed backwards must not extend grace forever, and a record
        // validated "in the future" is still a record we confirmed.
        guard now.timeIntervalSince(record.lastValidatedAt) <= grace else { return .lapsed }
        return .pro
    }

    /// True when the record is old enough that Gancho should try Lemon Squeezy
    /// again. A lapsed record always wants revalidation: reconnecting is the
    /// only way back to Pro.
    ///
    /// A clock BEHIND the stamp is due immediately. Otherwise moving the clock
    /// back would postpone revalidation indefinitely, and a refunded or revoked
    /// license would keep working for as long as the clock stayed wrong.
    public static func needsRevalidation(
        _ record: LicenseActivationRecord, now: Date,
        interval: TimeInterval = revalidationInterval
    ) -> Bool {
        let elapsed = now.timeIntervalSince(record.lastValidatedAt)
        return elapsed < 0 || elapsed >= interval
    }
}

/// Deterministic coding for the stored activation record: sorted keys and
/// ISO-8601 dates, so a record written today reads back identically tomorrow.
/// ISO-8601 truncates sub-seconds — callers comparing a re-read record must
/// compare identity, not whole-value equality.
extension JSONEncoder {
    static var license: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

extension JSONDecoder {
    static var license: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
