import GanchoDesign
import SwiftUI

/// Inline title editor shared by every iOS clip-detail presentation. Drafts
/// stay apart until Save succeeds; Cancel and failed writes preserve the last
/// durable title. `prominent` shows the title as the detail's heading, with
/// no section label, and edits it in place.
struct ClipTitleEditor: View {
    let onSave: @MainActor (String) async -> Bool
    var prominent = false
    /// Non-nil while editing. The caller keeps it, so it outlives this view.
    @Binding var draft: String?

    @State private var presentedTitle: String
    @State private var isSaving = false
    @State private var saveFailed = false

    init(
        title: String, draft: Binding<String?>, prominent: Bool = false,
        onSave: @escaping @MainActor (String) async -> Bool
    ) {
        self.onSave = onSave
        self.prominent = prominent
        _presentedTitle = State(initialValue: title)
        _draft = draft
    }

    private var isEditing: Bool { draft != nil }
    private var draftText: Binding<String> {
        Binding(get: { draft ?? "" }, set: { if draft != nil { draft = $0 } })
    }

    var body: some View {
        if prominent {
            Section { editor.listRowBackground(isEditing ? nil : Color.clear) }
        } else {
            Section("Title") { editor }
        }
    }

    @ViewBuilder private var editor: some View {
        if isEditing {
            TextField("Title", text: draftText)
                .textInputAutocapitalization(.sentences)
                .submitLabel(.done)
                .onSubmit { save() }
                .accessibilityIdentifier("detail-title-field")
            HStack {
                Button("Cancel") { cancel() }
                    .disabled(isSaving)
                    .accessibilityIdentifier("detail-cancel-title")
                Spacer()
                Button("Save") { save() }
                    .ganchoButtonStyle(.secondary)
                    .disabled(isSaving)
                    .accessibilityIdentifier("detail-save-title")
            }
        } else {
            HStack {
                Text(presentedTitle.isEmpty ? String(localized: "Untitled") : presentedTitle)
                    .foregroundStyle(
                        presentedTitle.isEmpty
                            ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary)
                    )
                    .font(
                        prominent
                            ? GanchoType.font(.title, size: 30, relativeTo: .title) : .body
                    )
                    .accessibilityIdentifier("detail-title")
                if !prominent { Spacer() }
                Button {
                    saveFailed = false
                    draft = presentedTitle
                } label: {
                    if prominent {
                        Image(systemName: "pencil")
                    } else {
                        Label("Edit", systemImage: "pencil")
                    }
                }
                .accessibilityLabel(Text("Edit title"))
                .accessibilityIdentifier("detail-edit-title")
                if prominent { Spacer(minLength: 0) }
            }
        }
        if saveFailed {
            Text("Couldn’t save the title.")
                .font(.caption)
                .foregroundStyle(GanchoTokens.Palette.danger)
        }
    }

    private func save() {
        guard !isSaving, let pending = draft else { return }
        isSaving = true
        saveFailed = false
        Task {
            let saved = await onSave(pending)
            isSaving = false
            guard saved else {
                saveFailed = true
                return
            }
            presentedTitle = pending.trimmingCharacters(in: .whitespacesAndNewlines)
            draft = nil
        }
    }

    private func cancel() {
        saveFailed = false
        draft = nil
    }
}
