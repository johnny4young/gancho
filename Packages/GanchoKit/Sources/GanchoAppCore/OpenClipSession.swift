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
    /// The clip a link opened, which the current list may not hold.
    public var linkedClip: ClipItem?
    /// The clip after a change made here. `current(_:)` picks the right copy.
    public var updatedItem: ClipItem?
    public var title = Edit()
    public var content = Edit()
    /// The last text saved here, for a view that loaded the older one.
    public var savedText: String?
    /// The image open full screen.
    public var fullImage: ClipItem?
    /// True while a parent keeps this clip open: a detail that disappears was
    /// then replaced by another one, not closed.
    public var isHeld = false

    public init(clipID: UUID, linkedClip: ClipItem? = nil, isHeld: Bool = false) {
        self.clipID = clipID
        self.linkedClip = linkedClip
        self.isHeld = isHeld
    }

    /// The newer of the caller's copy and the one changed here, so a clip marked
    /// as secret never falls back to an unmasked snapshot.
    public func current(_ item: ClipItem) -> ClipItem {
        guard let updatedItem, updatedItem.id == item.id, updatedItem.updatedAt >= item.updatedAt
        else { return item }
        return updatedItem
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
