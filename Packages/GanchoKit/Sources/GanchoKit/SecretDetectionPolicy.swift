import CryptoKit
import Foundation

/// User-facing secret detection category groups shared across preferences,
/// detection rules, and settings UI.
public enum SecretDetectionGroup: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case awsKeys
    case stripeKeys
    case githubTokens
    case slackTokens
    case otherAPIKeys
    case privateKeys
    case creditCards
    case passwords

    public var title: String {
        switch self {
        case .awsKeys: "AWS keys"
        case .stripeKeys: "Stripe keys"
        case .githubTokens: "GitHub tokens"
        case .slackTokens: "Slack tokens"
        case .otherAPIKeys: "Other API keys"
        case .privateKeys: "PEM private keys"
        case .creditCards: "Credit cards"
        case .passwords: "Probable passwords"
        }
    }
}

/// Content-free record of one user-approved false positive ("Not a secret").
/// Stores only salted SHA-256 hashes of the clip text and any matched spans so
/// no secret-shaped plaintext ever sits in preferences.
public struct SecretDetectionException: Sendable, Equatable, Hashable, Codable {
    public var textHash: String
    public var fragmentHashes: [String]

    public init(textHash: String, fragmentHashes: [String] = []) {
        self.textHash = textHash
        self.fragmentHashes = fragmentHashes
    }
}

/// Per-device secret-detection settings: disabled category groups plus
/// content-free hashes of clips/matches the user marked "Not a secret".
public struct SecretDetectionPolicy: Sendable, Equatable, Codable {
    public static let `default` = SecretDetectionPolicy()
    public static let maxExceptions = 500

    public var disabledGroups: Set<SecretDetectionGroup>
    public var exceptions: [SecretDetectionException]

    public init(
        disabledGroups: Set<SecretDetectionGroup> = [],
        exceptions: [SecretDetectionException] = []
    ) {
        self.disabledGroups = disabledGroups
        self.exceptions = Array(exceptions.suffix(Self.maxExceptions))
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawGroups =
            try container.decodeIfPresent([String].self, forKey: .disabledGroups) ?? []
        disabledGroups = Set(rawGroups.compactMap(SecretDetectionGroup.init(rawValue:)))
        let decoded =
            try container.decodeIfPresent([SecretDetectionException].self, forKey: .exceptions)
            ?? []
        exceptions = Array(decoded.suffix(Self.maxExceptions))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(
            disabledGroups.map(\.rawValue).sorted(), forKey: .disabledGroups)
        try container.encode(exceptions, forKey: .exceptions)
    }

    private enum CodingKeys: String, CodingKey {
        case disabledGroups
        case exceptions
    }

    public var exceptionCount: Int { exceptions.count }

    public func isEnabled(_ group: SecretDetectionGroup) -> Bool {
        !disabledGroups.contains(group)
    }

    public mutating func setGroup(_ group: SecretDetectionGroup, enabled: Bool) {
        if enabled {
            disabledGroups.remove(group)
        } else {
            disabledGroups.insert(group)
        }
    }

    /// Domain-separated SHA-256 hash so exception entries stay content-free and
    /// cannot collide with `ClipItem.contentHash`.
    public static func exceptionHash(of value: String) -> String {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        var hasher = SHA256()
        hasher.update(data: Data("gancho.secret-exception.v1:".utf8))
        hasher.update(data: Data(normalized.utf8))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Records the clip's full text hash plus the hashes of every triggering
    /// fragment so re-copying the clip — or an edited copy containing the same
    /// false-positive fragment — stays clean while other real secrets still trigger.
    public mutating func allow(fullText: String, matchedFragments: [String] = []) {
        allow(Self.makeException(fullText: fullText, matchedFragments: matchedFragments))
    }

    public static func makeException(
        fullText: String, matchedFragments: [String] = []
    ) -> SecretDetectionException {
        let textHash = exceptionHash(of: fullText)
        var seen: Set<String> = []
        let fragmentHashes = matchedFragments.compactMap { fragment -> String? in
            let trimmed = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let hash = exceptionHash(of: trimmed)
            return seen.insert(hash).inserted ? hash : nil
        }
        return SecretDetectionException(
            textHash: textHash, fragmentHashes: fragmentHashes.sorted())
    }

    /// Merges a precomputed exception entry into the live policy without
    /// clobbering concurrent changes to `disabledGroups` or other exceptions.
    public mutating func allow(_ exception: SecretDetectionException) {
        if let existingIndex = exceptions.firstIndex(where: { $0.textHash == exception.textHash }) {
            var existing = exceptions.remove(at: existingIndex)
            existing.fragmentHashes = Array(
                Set(existing.fragmentHashes).union(exception.fragmentHashes)
            ).sorted()
            exceptions.append(existing)
        } else {
            exceptions.append(exception)
        }

        if exceptions.count > Self.maxExceptions {
            exceptions.removeFirst(exceptions.count - Self.maxExceptions)
        }
    }

    public func isAllowed(fullText: String) -> Bool {
        guard !exceptions.isEmpty else { return false }
        let hash = Self.exceptionHash(of: fullText)
        return exceptions.contains { $0.textHash == hash }
    }

    public func isAllowed(fragment: String) -> Bool {
        guard !exceptions.isEmpty else { return false }
        let hash = Self.exceptionHash(of: fragment)
        return exceptions.contains { $0.fragmentHashes.contains(hash) }
    }

    /// Whether a card-kind clip still masks. Card exceptions hold the bare
    /// digits the detector matches, so `4111 1111…` and `4111-1111…` are one card.
    public func masksCard(_ text: String, detectSecrets: Bool) -> Bool {
        guard detectSecrets, isEnabled(.creditCards), !isAllowed(fullText: text) else {
            return false
        }
        return !isAllowed(fragment: String(text.filter { $0.isASCII && $0.isNumber }))
    }

    public mutating func clearExceptions() {
        exceptions.removeAll()
    }
}
