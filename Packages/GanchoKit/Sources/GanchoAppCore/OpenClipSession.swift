import Foundation
import GanchoKit
import Observation

/// What the user is doing with one open clip. The view that shows it can be
/// replaced at any moment, and a save can end after that or after another clip
/// opened, so the state lives here, one object per opening.
@MainActor @Observable
public final class OpenClipSession {
    public struct Edit: Equatable, Sendable {
        /// Non-nil while the field is being edited.
        public var draft: String?
        public var isSaving = false
        public var saveFailed = false

        public init() {}
    }

    public let clipID: UUID
    /// The last known copy. The loaded page may not hold the clip, or may hold
    /// an older copy; `current(_:)` picks the right one.
    public var item: ClipItem?
    public var title = Edit()
    public var content = Edit()
    /// The last text saved here, for a view that loaded the older one.
    public var savedText: String?
    /// The image open full screen.
    public var fullImage: ClipItem?
    /// True while a parent keeps this clip open: a detail that disappears was
    /// then replaced by another one, not closed.
    public var isHeld = false

    public init(clipID: UUID, item: ClipItem? = nil, isHeld: Bool = false) {
        self.clipID = clipID
        self.item = item
        self.isHeld = isHeld
    }

    /// The newer of the caller's copy and the last known one, so a clip marked
    /// as secret never falls back to an unmasked snapshot.
    public func current(_ shown: ClipItem) -> ClipItem {
        guard let item, item.id == shown.id, item.updatedAt >= shown.updatedAt else { return shown }
        return item
    }

    /// The clip to show, whether or not the loaded clips hold it.
    public func resolve(in clips: [ClipItem]) -> ClipItem? {
        clips.first { $0.id == clipID }.map(current) ?? item
    }

    /// Reads the clip again after a change made anywhere. False once it is
    /// deleted; a store that cannot answer keeps the last known copy.
    public func refresh(from store: any ClipboardStore) async -> Bool {
        do {
            guard let stored = try await store.item(id: clipID) else { return false }
            // A change that landed during the read is newer than what it found.
            if item.map({ $0.updatedAt <= stored.updatedAt }) ?? true { item = stored }
        } catch {}
        return true
    }

    /// Saves a field's draft once. The edit ends on success and stays open,
    /// marked as failed, otherwise.
    public func save(
        _ field: ReferenceWritableKeyPath<OpenClipSession, Edit>,
        write: (String) async -> Bool
    ) async {
        guard !self[keyPath: field].isSaving, let pending = self[keyPath: field].draft else {
            return
        }
        self[keyPath: field].isSaving = true
        self[keyPath: field].saveFailed = false
        if await write(pending) {
            self[keyPath: field] = Edit()
        } else {
            self[keyPath: field].isSaving = false
            self[keyPath: field].saveFailed = true
        }
    }
}
