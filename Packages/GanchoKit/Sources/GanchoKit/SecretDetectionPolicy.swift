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

/// Per-install HMAC key for exception hashes, kept in the Keychain by
/// `SecretExceptionKeyStore`. Without it, a hash of a short value could be
/// confirmed by guessing, so the policy matches nothing when it is missing.
public struct SecretExceptionKey: Sendable, Equatable {
    public static let byteCount = 32
    let bytes: Data

    public init?(bytes: Data) {
        guard bytes.count == Self.byteCount else { return nil }
        self.bytes = bytes
    }

    public static func random() -> SecretExceptionKey? {
        SecretExceptionKey(bytes: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
    }
}

/// One user-approved false positive ("Not a secret"): HMAC-SHA256 digests of
/// the clip text and its matched spans, plus the IDs of the demoted clips so
/// "Mark as secret" can find it. No clip text is stored.
public struct SecretDetectionException: Sendable, Equatable, Hashable, Codable {
    public var textHash: String
    public var fragmentHashes: [String]
    public var clipIDs: Set<UUID>
    /// False for partial per-finding exceptions so full-clip checks stay blocked.
    public var allowsFullText: Bool

    public init(
        textHash: String,
        fragmentHashes: [String] = [],
        clipIDs: Set<UUID> = [],
        allowsFullText: Bool = true
    ) {
        self.textHash = textHash
        self.fragmentHashes = fragmentHashes
        self.clipIDs = clipIDs
        self.allowsFullText = allowsFullText
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        textHash = try container.decode(String.self, forKey: .textHash)
        fragmentHashes = try container.decodeIfPresent([String].self, forKey: .fragmentHashes) ?? []
        clipIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .clipIDs) ?? []
        let decodedAllowsFull =
            try container.decodeIfPresent(Bool.self, forKey: .allowsFullText) ?? true
        allowsFullText =
            decodedAllowsFull && !textHash.hasPrefix(SecretDetectionPolicy.partialPrefix)
    }
}

/// Per-device secret-detection settings: disabled category groups plus keyed
/// hashes of clips/matches the user marked "Not a secret".
public struct SecretDetectionPolicy: Sendable, Equatable, Codable {
    public static let `default` = SecretDetectionPolicy()
    public static let maxExceptions = 500
    /// Prefixed onto partial exception hashes so older builds cannot treat them as full-text allows.
    static let partialPrefix = "partial:"

    private static func baseHash(of textHash: String) -> String {
        textHash.hasPrefix(partialPrefix)
            ? String(textHash.dropFirst(partialPrefix.count)) : textHash
    }

    public var disabledGroups: Set<SecretDetectionGroup>
    public var exceptions: [SecretDetectionException]
    /// Never encoded; the app loads it from the Keychain after decoding.
    public var exceptionKey: SecretExceptionKey?

    public init(
        disabledGroups: Set<SecretDetectionGroup> = [],
        exceptions: [SecretDetectionException] = [],
        exceptionKey: SecretExceptionKey? = nil
    ) {
        self.disabledGroups = disabledGroups
        self.exceptions = Array(exceptions.suffix(Self.maxExceptions))
        self.exceptionKey = exceptionKey
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawGroups =
            try container.decodeIfPresent([String].self, forKey: .disabledGroups) ?? []
        disabledGroups = Set(rawGroups.compactMap(SecretDetectionGroup.init(rawValue:)))
        // Plain SHA-256 entries from development builds sit under another key
        // and are dropped: they cannot be re-keyed without the original text.
        let decoded =
            try container.decodeIfPresent(
                [SecretDetectionException].self, forKey: .keyedExceptions) ?? []
        exceptions = Array(decoded.suffix(Self.maxExceptions))
        exceptionKey = nil
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(
            disabledGroups.map(\.rawValue).sorted(), forKey: .disabledGroups)
        try container.encode(exceptions, forKey: .keyedExceptions)
    }

    private enum CodingKeys: String, CodingKey {
        case disabledGroups
        case keyedExceptions
    }

    public var exceptionCount: Int { exceptions.count }

    /// The same exceptions with every category enabled, for gates that only
    /// honor what the user explicitly allowed.
    public var exceptionsOnly: SecretDetectionPolicy {
        var policy = self
        policy.disabledGroups = []
        return policy
    }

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

    /// HMAC-SHA256 of the trimmed value under the per-install key; nil without one.
    public func exceptionHash(of value: String) -> String? {
        guard let exceptionKey else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = HMAC<SHA256>.authenticationCode(
            for: Data(normalized.utf8), using: SymmetricKey(data: exceptionKey.bytes))
        return code.map { String(format: "%02x", $0) }.joined()
    }

    /// Records the clip's full text hash plus the hashes of every triggering
    /// fragment so re-copying the clip — or an edited copy containing the same
    /// false-positive fragment — stays clean while other real secrets still trigger.
    public mutating func allow(
        fullText: String,
        matchedFragments: [String] = [],
        clipID: UUID? = nil,
        allowsFullText: Bool = true
    ) {
        guard
            let exception = makeException(
                fullText: fullText, matchedFragments: matchedFragments, clipID: clipID,
                allowsFullText: allowsFullText)
        else { return }
        allow(exception)
    }

    /// Nil without a key, or for partial exceptions with no fragment hashes.
    public func makeException(
        fullText: String,
        matchedFragments: [String] = [],
        clipID: UUID? = nil,
        allowsFullText: Bool = true
    ) -> SecretDetectionException? {
        guard let baseHash = exceptionHash(of: fullText) else { return nil }
        var seen: Set<String> = []
        let fragmentHashes = matchedFragments.compactMap { fragment -> String? in
            let trimmed = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let hash = exceptionHash(of: trimmed) else { return nil }
            return seen.insert(hash).inserted ? hash : nil
        }
        if !allowsFullText, fragmentHashes.isEmpty { return nil }
        let storedHash = allowsFullText ? baseHash : Self.partialPrefix + baseHash
        return SecretDetectionException(
            textHash: storedHash,
            fragmentHashes: fragmentHashes.sorted(),
            clipIDs: clipID.map { [$0] } ?? [],
            allowsFullText: allowsFullText)
    }

    /// Merges a precomputed exception entry into the live policy without
    /// clobbering concurrent changes to `disabledGroups` or other exceptions.
    public mutating func allow(_ exception: SecretDetectionException) {
        let incomingBase = Self.baseHash(of: exception.textHash)
        var mergedAllowsFull = exception.allowsFullText
        var mergedFragments = Set(exception.fragmentHashes)
        var mergedClipIDs = exception.clipIDs

        exceptions.removeAll { existing in
            guard Self.baseHash(of: existing.textHash) == incomingBase else { return false }
            mergedAllowsFull = mergedAllowsFull || existing.allowsFullText
            mergedFragments.formUnion(existing.fragmentHashes)
            mergedClipIDs.formUnion(existing.clipIDs)
            return true
        }
        let storedHash = mergedAllowsFull ? incomingBase : Self.partialPrefix + incomingBase
        exceptions.append(
            SecretDetectionException(
                textHash: storedHash,
                fragmentHashes: mergedFragments.sorted(),
                clipIDs: mergedClipIDs,
                allowsFullText: mergedAllowsFull))

        if exceptions.count > Self.maxExceptions {
            exceptions.removeFirst(exceptions.count - Self.maxExceptions)
        }
    }

    /// True when this clip was demoted with "Not a secret" on this device.
    public func wasDemoted(clipID: UUID) -> Bool {
        exceptions.contains { $0.allowsFullText && $0.clipIDs.contains(clipID) }
    }

    /// Forgets the exception a demoted clip created ("Mark as secret").
    public mutating func revoke(clipID: UUID, fullText: String?) {
        let textHash = fullText.flatMap { exceptionHash(of: $0) }
        exceptions.removeAll { entry in
            entry.clipIDs.contains(clipID)
                || (textHash != nil && Self.baseHash(of: entry.textHash) == textHash)
        }
    }

    public func isAllowed(fullText: String) -> Bool {
        guard !exceptions.isEmpty, let hash = exceptionHash(of: fullText) else { return false }
        return exceptions.contains { $0.allowsFullText && $0.textHash == hash }
    }

    public func isAllowed(fragment: String) -> Bool {
        guard !exceptions.isEmpty, let hash = exceptionHash(of: fragment) else { return false }
        return exceptions.contains { $0.fragmentHashes.contains(hash) }
    }

    /// Whether a card-kind clip masks. Only the card toggle or an exception
    /// unmasks it; exceptions hold the bare digits the detector matches, so
    /// `4111 1111…` and `4111-1111…` are one card.
    public func masksCard(_ text: String) -> Bool {
        guard isEnabled(.creditCards), !isAllowed(fullText: text) else { return false }
        return !isAllowed(fragment: String(text.filter { $0.isASCII && $0.isNumber }))
    }

    public mutating func clearExceptions() {
        exceptions.removeAll()
    }
}
