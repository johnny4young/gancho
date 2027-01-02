import ClipboardCore
import CryptoKit
import Foundation
import GanchoAI
import GanchoKit

/// One donated Spotlight row: content-SAFE fields only. There is no field for
/// full clip text on purpose — the type is the boundary.
public struct SpotlightEntry: Sendable, Hashable {
    public let id: UUID
    /// The clip's title, or its first preview line when untitled — with
    /// secret-shaped spans structurally redacted (see `entry(for:)`).
    public let title: String
    /// The stored preview, structurally redacted: unsafe ITEMS never map to
    /// an entry at all, and secret-shaped spans hiding inside an otherwise
    /// ordinary curated clip become `[redacted]` before donation.
    public let summary: String
    /// The kind's raw token, for the result row's subtitle.
    public let kindLabel: String
}

/// The system-index writer the service drives. The CoreSpotlight adapter
/// is constructed by the app shells; tests use a fake, so the reconcile policy (what
/// is donated, when the domain is wiped) is fully unit-testable.
public protocol SpotlightIndexing: Sendable {
    /// Replace the entire Gancho domain with `entries` (wipe + index).
    func replaceAll(with entries: [SpotlightEntry]) async throws
    /// Remove these clips, leaving the rest of the domain.
    func remove(_ ids: [UUID]) async throws
    /// Remove every Gancho donation from the system index.
    func removeAll() async throws
}

/// What the index last took, as a hash so no clip text is kept. Unknown while a
/// write runs, and after one that failed or overlapped another.
private actor LandedEntries {
    private var digest: Int?
    private var writes = 0

    /// Returns the new write's number, or nil when the index already has `entries`.
    func beginWrite(_ entries: Set<SpotlightEntry>) -> Int? {
        digest == entries.hashValue ? nil : beginWrite()
    }

    func beginWrite() -> Int {
        digest = nil
        writes += 1
        return writes
    }

    /// `entries` is nil when the write failed.
    func finish(_ write: Int, landed entries: Set<SpotlightEntry>?) {
        // Overlapping writes can mix, so the one still running must not count either.
        guard write == writes else {
            _ = beginWrite()
            return
        }
        digest = entries?.hashValue
    }
}

/// Donates the curated Library — snippets and pinned clips ONLY — to
/// Spotlight, and nothing else, ever. Raw history, sensitive/expiring clips,
/// and masked credential kinds are excluded at the mapping layer, so a bug in
/// a caller cannot widen the surface. The one write shape is RECONCILE:
/// recompute the full curated set and replace the domain — after any curation
/// change (promote, demote, pin, unpin, delete) a reconcile IS the immediate
/// removal the demoted/deleted item needs, with no per-mutation bookkeeping.
/// The curated set is small by construction, so a full replace stays cheap. A
/// set the index already has is not written again: a replace wipes first, and
/// sync asks for a pass after every upload. Keep one instance to get that.
public struct LibrarySpotlightService: Sendable {
    /// Pinned clips sit at the head of `recentForBrowse`; they are collected
    /// page by page so one over-pinned library cannot trigger an unbounded
    /// read. The cap is defensive — tiers bound pins far below it.
    static let pageSize = 50
    static let maxPinned = 500
    /// Stored previews are the first 120 characters of a clip, whole or cut.
    static let previewLength = 120

    private let index: any SpotlightIndexing
    private let landed = LandedEntries()

    public init(index: any SpotlightIndexing) {
        self.index = index
    }

    /// The safety boundary, applied item by item: only a non-sensitive,
    /// non-expiring clip whose kind shows unmasked previews may become an
    /// entry. Archived clips never reach here (every read excludes them).
    /// The donated text additionally passes the same structural secret
    /// redaction the model inputs use — a vendor token hiding inside an
    /// otherwise ordinary pinned memo must not become system-searchable just
    /// because the detector didn't classify the whole clip.
    /// `text` is the clip's full text, needed when the preview may be a cut of it:
    /// half a secret matches no pattern, so without it a cut clip stays out.
    public static func entry(for item: ClipItem, text: String? = nil) -> SpotlightEntry? {
        guard isDonatable(item), let source = text ?? (needsText(item) ? nil : item.preview)
        else { return nil }
        let summary = ModelInputSanitizer.sanitizedPrefix(
            of: source, length: max(previewLength, item.preview.count))
        let firstLine = summary.split(separator: "\n").first.map(String.init) ?? ""
        let title =
            item.title.isEmpty
            ? firstLine
            : HeuristicAnnotator.sanitizedTitle(item.title, of: source, kind: item.kind)
        guard !title.isEmpty else { return nil }
        return SpotlightEntry(
            id: item.id, title: title, summary: summary, kindLabel: item.kind.rawValue)
    }

    /// Image and file previews are labels, not cuts of a text.
    private static func needsText(_ item: ClipItem) -> Bool {
        item.preview.count >= previewLength && item.kind != .image && item.kind != .fileReference
    }

    private static func isDonatable(_ item: ClipItem) -> Bool {
        !item.isSensitive && item.expiresAt == nil && !item.kind.prefersMaskedPreview
    }

    /// Recomputes the curated set (snippets + pinned, de-duplicated, safety-
    /// filtered) and replaces the Spotlight domain with it. `enabled: false`
    /// wipes the domain instead — the Settings toggle takes effect immediately.
    /// Returns whether the system-index write actually landed, so callers can
    /// surface a content-free diagnostic instead of silently breaking the
    /// toggle's "removed immediately" promise; the next reconcile (any
    /// curation change, or launch) retries from scratch either way.
    @discardableResult
    public func reconcile(
        store: any ClipReading & SnippetStoring, enabled: Bool
    ) async -> Bool {
        guard enabled else {
            let write = await landed.beginWrite()
            do {
                try await index.removeAll()
                await landed.finish(write, landed: [])
                return true
            } catch {
                await landed.finish(write, landed: nil)
                return false
            }
        }
        var entries: [SpotlightEntry] = []
        do {
            var seen = Set<UUID>()
            for item in try await store.snippets() + pinnedItems(store: store)
            where seen.insert(item.id).inserted && Self.isDonatable(item) {
                var text: String?
                if Self.needsText(item) {
                    do {
                        text = try await store.content(for: item.id)?.plainText.map {
                            ContentNormalizer.canonicalText($0, kind: item.kind)
                        }
                    } catch is CryptoKitError {
                        // Sealed under a lost key, so it never reads again. Giving up here
                        // would keep every later removal out of the index.
                        continue
                    }
                }
                if let entry = Self.entry(for: item, text: text) { entries.append(entry) }
            }
        } catch {
            // A failed read is not an empty library: leave the index alone
            // instead of replacing it with nothing.
            return false
        }
        let set = Set(entries)
        guard let write = await landed.beginWrite(set) else { return true }
        do {
            try await index.replaceAll(with: entries)
            await landed.finish(write, landed: set)
            return true
        } catch {
            await landed.finish(write, landed: nil)
            return false
        }
    }

    /// Takes deleted clips out of the index without a full pass, for a process
    /// about to exit. The next pass writes the whole set again.
    public func remove(_ ids: [UUID]) async {
        let write = await landed.beginWrite()
        try? await index.remove(ids)
        await landed.finish(write, landed: nil)
    }

    /// The pinned prefix of the browse order, page by page: pins float first,
    /// so collection stops at the first unpinned row.
    private func pinnedItems(store: any ClipReading) async throws -> [ClipItem] {
        var pinned: [ClipItem] = []
        var offset = 0
        while pinned.count < Self.maxPinned {
            let page = try await store.recentForBrowse(offset: offset, limit: Self.pageSize)
            guard !page.isEmpty else { break }
            let prefix = page.prefix(while: \.isPinned)
            pinned.append(contentsOf: prefix)
            if prefix.count < page.count { break }
            offset += page.count
        }
        return pinned
    }
}
