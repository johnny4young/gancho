import GanchoAppCore
import GanchoDesign
import SwiftUI

/// Inline title editor shared by every iOS clip-detail presentation. Drafts
/// stay apart until Save succeeds; Cancel and failed writes preserve the last
/// durable title. `prominent` shows the title as the detail's heading, with
/// no section label, and edits it in place.
struct ClipTitleEditor: View {
    let title: String
    let session: OpenClipSession
    var prominent = false
    let onSave: @MainActor (String) async -> Bool

    private var edit: OpenClipSession.Edit { session.title }
    private var isEditing: Bool { edit.draft != nil }
    private var draftText: Binding<String> {
        Binding(get: { edit.draft ?? "" }, set: { if isEditing { session.title.draft = $0 } })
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
                    .disabled(edit.isSaving)
                    .accessibilityIdentifier("detail-cancel-title")
                Spacer()
                Button("Save") { save() }
                    .ganchoButtonStyle(.secondary)
                    .disabled(edit.isSaving)
                    .accessibilityIdentifier("detail-save-title")
            }
        } else {
            HStack {
                Text(title.isEmpty ? String(localized: "Untitled") : title)
                    .foregroundStyle(
                        title.isEmpty
                            ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary)
                    )
                    .font(
                        prominent
                            ? GanchoType.font(.title, size: 30, relativeTo: .title) : .body
                    )
                    .accessibilityIdentifier("detail-title")
                if !prominent { Spacer() }
                Button {
                    session.title = OpenClipSession.Edit()
                    session.title.draft = title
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
        if edit.saveFailed {
            Text("Couldn’t save the title.")
                .font(.caption)
                .foregroundStyle(GanchoTokens.Palette.danger)
        }
    }

    private func save() {
        Task { await session.save(\.title, write: onSave) }
    }

    private func cancel() {
        session.title = OpenClipSession.Edit()
    }
}
