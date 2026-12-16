import Foundation
import GanchoKit

/// On-device intelligence toggles (the design's "Intelligence" screen). Each
/// one gates a REAL enrichment stage — never a decorative switch. The
/// deterministic tier-0 classifier is always on and has no toggle here.
///
/// Persisted as one JSON blob under a single defaults key. Decoding tolerates
/// missing keys (a newly added toggle defaults on instead of resetting the
/// others), so the blob survives across versions.
public struct IntelligencePreferences: Sendable, Equatable, Codable {
    /// Tier 1 — Apple Intelligence writes a short, specific title (fallback-safe).
    public var intelligentTitles: Bool
    /// On-device sentence embeddings index history for meaning-based search.
    public var semanticSearch: Bool
    /// On-device OCR makes image clips findable by the words inside them.
    public var searchableScreenshots: Bool
    /// Detect copied secrets and mask + auto-expire them (the deterministic
    /// detector; the password-manager veto is separate and always on).
    public var detectSecrets: Bool
    /// Per-category toggles and keyed (HMAC) hashes of clips/matches the user
    /// marked "Not a secret".
    public var secretDetection: SecretDetectionPolicy
    /// Tier 1 — Apple Intelligence rewrites a clip on demand (summarize, fix
    /// grammar, change tone, key points) before pasting. On-device only.
    public var smartPaste: Bool
    /// Suggest the board a clip likely belongs to, from the semantic neighbors
    /// of how you've filed before. Only ever suggests — never files silently.
    public var autoBoard: Bool
    /// Offer the clip you usually paste into the app in front. Off by default:
    /// it keeps a local paste log only while on.
    public var upNext: Bool

    public init(
        intelligentTitles: Bool = true,
        semanticSearch: Bool = true,
        searchableScreenshots: Bool = true,
        detectSecrets: Bool = true,
        secretDetection: SecretDetectionPolicy = .default,
        smartPaste: Bool = true,
        autoBoard: Bool = true,
        upNext: Bool = false
    ) {
        self.intelligentTitles = intelligentTitles
        self.semanticSearch = semanticSearch
        self.searchableScreenshots = searchableScreenshots
        self.detectSecrets = detectSecrets
        self.secretDetection = secretDetection
        self.smartPaste = smartPaste
        self.autoBoard = autoBoard
        self.upNext = upNext
    }

    /// Missing keys default ON — adding a toggle later must not silently flip
    /// the others off when an older blob is read back. Up next is the opt-in
    /// exception and stays off.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        intelligentTitles =
            try container.decodeIfPresent(Bool.self, forKey: .intelligentTitles) ?? true
        semanticSearch = try container.decodeIfPresent(Bool.self, forKey: .semanticSearch) ?? true
        searchableScreenshots =
            try container.decodeIfPresent(Bool.self, forKey: .searchableScreenshots) ?? true
        detectSecrets = try container.decodeIfPresent(Bool.self, forKey: .detectSecrets) ?? true
        secretDetection =
            try container.decodeIfPresent(SecretDetectionPolicy.self, forKey: .secretDetection)
            ?? .default
        smartPaste = try container.decodeIfPresent(Bool.self, forKey: .smartPaste) ?? true
        autoBoard = try container.decodeIfPresent(Bool.self, forKey: .autoBoard) ?? true
        upNext = try container.decodeIfPresent(Bool.self, forKey: .upNext) ?? false
    }

    private static let defaultsKey = "intelligence-preferences"

    public static func load(from defaults: UserDefaults) -> IntelligencePreferences {
        guard let data = defaults.data(forKey: defaultsKey),
            let prefs = try? JSONDecoder().decode(IntelligencePreferences.self, from: data)
        else { return IntelligencePreferences() }
        return prefs
    }

    public func save(to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}
