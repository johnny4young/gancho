import Foundation

/// The Library snippet editor's working copy: the fields as the store holds
/// them and as the user has typed them. A reload from the store only moves the
/// stored side; a field the user changed keeps their text until it is saved,
/// and a field they have not touched follows the store.
public struct SnippetDraft: Sendable, Equatable {
    public struct Fields: Sendable, Equatable {
        public var title: String
        public var keyword: String
        public var body: String
        public var isLiteralText: Bool

        public init(
            title: String = "", keyword: String = "", body: String = "",
            isLiteralText: Bool = false
        ) {
            self.title = title
            self.keyword = keyword
            self.body = body
            self.isLiteralText = isLiteralText
        }
    }

    public private(set) var snippetID: UUID?
    public private(set) var stored: Fields
    public var edited: Fields
    public private(set) var isMissing = false

    public init(snippetID: UUID? = nil, stored: Fields = Fields()) {
        self.snippetID = snippetID
        self.stored = stored
        self.edited = stored
    }

    public var isDirty: Bool { edited != stored }

    public var requiresRecovery: Bool { isMissing && isDirty }

    /// Disappearance never settles a pending edit or affects another editor.
    public mutating func markMissing(snippetID: UUID) {
        guard self.snippetID == snippetID else { return }
        isMissing = true
    }

    /// Adopt what the store now holds. Another snippet replaces the draft
    /// outright; the same snippet keeps every field the user has changed.
    public mutating func reload(snippetID: UUID, stored incoming: Fields) {
        guard snippetID == self.snippetID else {
            self = SnippetDraft(snippetID: snippetID, stored: incoming)
            return
        }
        guard !isMissing else { return }
        edited = Fields(
            title: edited.title == stored.title ? incoming.title : edited.title,
            keyword: edited.keyword == stored.keyword ? incoming.keyword : edited.keyword,
            body: edited.body == stored.body ? incoming.body : edited.body,
            isLiteralText: edited.isLiteralText == stored.isLiteralText
                ? incoming.isLiteralText : edited.isLiteralText)
        stored = incoming
    }

    /// The store accepted `saved` for `snippetID`. A save that lands after the
    /// editor moved to another snippet changes nothing here.
    public mutating func markSaved(snippetID: UUID, _ saved: Fields) {
        guard snippetID == self.snippetID, !isMissing else { return }
        stored = saved
    }
}

/// Coalesces overlapping explicit draft saves so a rapid edit + toggle never
/// drops the second change, and never retries automatically after a failure.
public struct SnippetDraftSaveQueue: Sendable, Equatable {
    public private(set) var pendingSave = false

    public init() {}

    /// Returns `true` when the caller should start saving now. If a save is
    /// already in flight, records one pending follow-up and returns `false`.
    public mutating func enqueue(isSaving: Bool, draft: SnippetDraft) -> Bool {
        guard draft.snippetID != nil, !draft.isMissing else { return false }
        if isSaving {
            pendingSave = true
            return false
        }
        guard draft.isDirty else { return false }
        pendingSave = false
        return true
    }

    /// Consumes `pendingSave` after a save completes and returns whether one
    /// follow-up save should run for `snippetID`.
    public mutating func complete(
        succeeded: Bool, snippetID: UUID, draft: SnippetDraft
    ) -> Bool {
        let hadPending = pendingSave
        pendingSave = false
        return succeeded && hadPending && draft.snippetID == snippetID && !draft.isMissing
            && draft.isDirty
    }
}
