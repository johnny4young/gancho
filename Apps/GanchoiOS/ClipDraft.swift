import Foundation

/// The open clip's unsaved edits; nil means that field is not being edited.
struct ClipDraft: Equatable {
    private var clipID: UUID?
    private var titleText: String?
    private var contentText: String?

    init() {}

    private init(clipID: UUID) { self.clipID = clipID }

    /// Reads as empty for any other clip, so a draft never shows, or saves, on
    /// the wrong one.
    subscript(title id: UUID) -> String? {
        get { clipID == id ? titleText : nil }
        set {
            claim(id)
            titleText = newValue
        }
    }

    subscript(content id: UUID) -> String? {
        get { clipID == id ? contentText : nil }
        set {
            claim(id)
            contentText = newValue
        }
    }

    private mutating func claim(_ id: UUID) {
        if clipID != id { self = ClipDraft(clipID: id) }
    }
}
