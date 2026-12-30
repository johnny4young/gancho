import Foundation

/// Privacy-safe metadata presentation shared by every system surface that can
/// outlive the foreground app, including widgets and App Entities.
public enum ClipSafePresentation {
    public static let masked = "•••"

    /// Defense in depth: detector-flagged rows are sensitive, and inherently
    /// secret kinds stay masked even if malformed legacy/sync data lost its
    /// sensitivity flag.
    public static func requiresMasking(_ item: ClipItem) -> Bool {
        requiresMasking(kind: item.kind, isSensitive: item.isSensitive)
    }

    public static func requiresMasking(kind: ClipContentKind, isSensitive: Bool) -> Bool {
        isSensitive || kind.prefersMaskedPreview
    }

    /// SQL literal list of kinds that require masking (`'secret', 'creditCard', 'jwt'`),
    /// derived from `ClipContentKind.prefersMaskedPreview` for live queries.
    static var maskedKindsSQL: String {
        ClipContentKind.allCases.filter(\.prefersMaskedPreview)
            .map { "'\($0.rawValue)'" }.joined(separator: ", ")
    }

    /// SQL predicate matching rows that do not require masking — the SQL
    /// counterpart of `!requiresMasking(_:)`.
    static func isUnprotectedSQL(alias: String? = nil) -> String {
        let prefix = alias.map { "\($0)." } ?? ""
        return "(\(prefix)isSensitive = 0 AND \(prefix)kind NOT IN (\(maskedKindsSQL)))"
    }

    /// SQL predicate matching rows that require masking — the SQL
    /// counterpart of `requiresMasking(_:)`.
    static func isProtectedSQL(alias: String? = nil) -> String {
        let prefix = alias.map { "\($0)." } ?? ""
        return "(\(prefix)isSensitive = 1 OR \(prefix)kind IN (\(maskedKindsSQL)))"
    }

    /// The stored masked preview ("●●●● 4Q2v") of a protected clip, or the
    /// plain mask when the stored text is not mask-shaped (a legacy or synced
    /// row that never went through capture masking).
    public static func maskedTail(for item: ClipItem) -> String {
        let parts = item.preview.split(separator: " ", omittingEmptySubsequences: false)
        let bullets = parts.first.map { !$0.isEmpty && $0.allSatisfy { $0 == "●" } } ?? false
        let tailOK = parts.count == 1 || (parts.count == 2 && (1...4).contains(parts[1].count))
        return bullets && tailOK ? item.preview : masked
    }

    public static func displayText(for item: ClipItem) -> String {
        displayText(for: item, privateMode: false)
    }

    public static func displayText(for item: ClipItem, privateMode: Bool) -> String {
        guard !privateMode, !requiresMasking(item) else { return masked }
        let body = item.preview.isEmpty ? item.title : item.preview
        return ByteSize.humanizedPreview(body)
    }
}

/// A clip as a widget shows it on the home/lock screen. Deliberately tiny and
/// `Sendable`: it carries only what a glanceable row needs and NEVER the raw
/// content of a sensitive clip (the masking happens when the entry is built,
/// so a secret can't reach the lock screen even if the view is careless).
public struct WidgetClipEntry: Identifiable, Sendable, Equatable, Codable {
    public let id: UUID
    /// Title for non-sensitive clips; empty for sensitive ones.
    public let title: String
    /// One-line text safe to render anywhere — masked (`•••`) for sensitive clips.
    public let displayText: String
    public let kind: ClipContentKind
    public let isSensitive: Bool
    /// Source app bundle id and capture time for the row's metadata line; nil
    /// when unknown. These are metadata, not content — shown even for masked
    /// clips (the secret itself stays masked in `displayText`). Optional so
    /// older cached timelines still decode.
    public let sourceAppBundleID: String?
    public let createdAt: Date?
    /// The stored mask of a protected clip ("●●●● 4Q2v"), shown under its
    /// kind like the app's rows; nil for every other clip.
    public let maskedTail: String?
    /// When the clip expires, for a protected row's time left.
    public let expiresAt: Date?

    public init(
        id: UUID, title: String, displayText: String, kind: ClipContentKind, isSensitive: Bool,
        sourceAppBundleID: String? = nil, createdAt: Date? = nil, maskedTail: String? = nil,
        expiresAt: Date? = nil
    ) {
        self.id = id
        self.title = title
        self.displayText = displayText
        self.kind = kind
        self.isSensitive = isSensitive
        self.sourceAppBundleID = sourceAppBundleID
        self.createdAt = createdAt
        self.maskedTail = maskedTail
        self.expiresAt = expiresAt
    }

    /// Deep-link URL that opens this clip in the app (`gancho://clip/<id>`).
    public var deepLinkURL: URL? { WidgetClips.deepLink(to: id) }
}

/// Builds widget entries from clips. The single place the home/lock-screen
/// masking rule lives: a sensitive clip keeps no title and no preview, only
/// its stored mask (the app rows' "●●●● 4Q2v"), so the secret itself never
/// travels into a widget timeline, which the system may cache.
public enum WidgetClips {
    public static let masked = ClipSafePresentation.masked

    public static func entries(from items: [ClipItem], limit: Int = 3) -> [WidgetClipEntry] {
        items.prefix(limit).map { item in
            if ClipSafePresentation.requiresMasking(item) {
                return WidgetClipEntry(
                    id: item.id, title: "", displayText: masked, kind: item.kind,
                    isSensitive: true, sourceAppBundleID: item.sourceAppBundleID,
                    createdAt: item.createdAt,
                    maskedTail: ClipSafePresentation.maskedTail(for: item),
                    expiresAt: item.expiresAt)
            }
            return WidgetClipEntry(
                id: item.id, title: item.title,
                displayText: ClipSafePresentation.displayText(for: item),
                kind: item.kind, isSensitive: false, sourceAppBundleID: item.sourceAppBundleID,
                createdAt: item.createdAt, expiresAt: item.expiresAt)
        }
    }

    /// The large widget's board chips after "All": Favorites first, then the
    /// user's boards in the app's order, `limit` in all.
    public static func boardChips(_ boards: [Pinboard], limit: Int = 3) -> [Pinboard] {
        let system = boards.filter(\.isSystem)
        let user = boards.filter { !$0.isSystem }.sorted { $0.sortIndex < $1.sortIndex }
        return Array((system + user).prefix(max(limit, 0)))
    }

    /// The `gancho://clip/<uuid>` link that opens one clip in the app.
    public static func deepLink(to id: UUID) -> URL? {
        URL(string: "gancho://clip/\(id.uuidString)")
    }

    /// When a timeline should refresh: at the regular interval, or sooner
    /// when a row expires first, so an expired row never lingers.
    public static func nextRefresh(
        after now: Date, entries: [WidgetClipEntry], interval: TimeInterval = 900
    ) -> Date {
        let regular = now.addingTimeInterval(interval)
        let expiry = entries.compactMap(\.expiresAt).filter { $0 > now }.min()
        return min(regular, expiry ?? regular)
    }

    /// Parses a `gancho://clip/<uuid>` deep link back into a clip id.
    public static func clipID(fromDeepLink url: URL) -> UUID? {
        guard url.scheme == "gancho", url.host == "clip" else { return nil }
        return UUID(uuidString: url.lastPathComponent)
    }
}
