import Foundation
import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

/// Explicit iOS editor for a text-backed clip. The bound durable value changes
/// only after Save succeeds; Cancel and failed writes leave history untouched.
struct ClipTextEditor: View {
    @Binding var text: String
    let session: OpenClipSession
    let kind: ClipContentKind
    let onSave: @MainActor (String) async -> Bool

    @State private var showsRawMarkdown = false

    private var edit: OpenClipSession.Edit { session.content }
    private var isEditing: Bool { edit.draft != nil }

    var body: some View {
        let renderedText = displayText
        let hasTable = MarkdownTableParser.hasPreviewableTable(in: renderedText, kind: kind)
        Section("Content") {
            if isEditing {
                editor
            } else {
                HStack(spacing: GanchoTokens.Spacing.sm) {
                    Button("Edit", systemImage: "pencil") { beginEditing() }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(Text("Edit content"))
                        .accessibilityIdentifier("detail-edit-content")
                    if hasTable {
                        Spacer(minLength: 0)
                        MarkdownPreviewToggleButton(
                            showsRaw: $showsRawMarkdown,
                            identifier: "detail-markdown-toggle"
                        )
                        .buttonStyle(.borderless)
                    }
                }
                if hasTable, !showsRawMarkdown {
                    MarkdownPreviewView(text: renderedText)
                        .accessibilityIdentifier("detail-content")
                } else {
                    Text(renderedText)
                        .font(kind == .code ? .body.monospaced() : .body)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("detail-content")
                }
            }
        }
        .onChange(of: text) { _, _ in
            guard !isEditing else { return }
            showsRawMarkdown = false
        }
    }

    private var editor: some View {
        Group {
            DraftField(session: session, edit: \.content) { text in
                TextEditor(text: text)
                    .font(kind == .code ? .body.monospaced() : .body)
                    .frame(minHeight: 220)
                    .accessibilityIdentifier("detail-content-field")
            }
            if isBlank {
                Text("Content can’t be empty.")
                    .font(.caption)
                    .foregroundStyle(GanchoTokens.Palette.danger)
            } else if edit.saveFailed {
                Text("Couldn’t save the content.")
                    .font(.caption)
                    .foregroundStyle(GanchoTokens.Palette.danger)
            }
            HStack {
                Button("Cancel") { cancel() }
                    .disabled(edit.isSaving)
                    .accessibilityIdentifier("detail-cancel-content")
                Spacer()
                Button("Save") { save() }
                    .ganchoButtonStyle(.secondary)
                    .disabled(edit.isSaving || isBlank)
                    .accessibilityIdentifier("detail-save-content")
            }
        }
    }

    private var isBlank: Bool {
        (edit.draft ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var displayText: String {
        text.count > 8000 ? String(text.prefix(8000)) + "\n…" : text
    }

    private func beginEditing() {
        session.content = OpenClipSession.Edit()
        session.content.draft = text
    }

    private func save() {
        guard !isBlank else { return }
        Task {
            await session.save(\.content) { pending in
                guard await onSave(pending) else { return false }
                text = pending
                showsRawMarkdown = false
                return true
            }
        }
    }

    private func cancel() {
        session.content = OpenClipSession.Edit()
    }
}

/// Types into its own state and copies it to the session. A field bound to the
/// session itself is updated again by every write, even one that changes
/// nothing, and that can land between a tap and the caret it places.
struct DraftField<Field: View>: View {
    let session: OpenClipSession
    let edit: ReferenceWritableKeyPath<OpenClipSession, OpenClipSession.Edit>
    let field: (Binding<String>) -> Field
    @State private var text: String

    init(
        session: OpenClipSession,
        edit: ReferenceWritableKeyPath<OpenClipSession, OpenClipSession.Edit>,
        @ViewBuilder field: @escaping (Binding<String>) -> Field
    ) {
        self.session = session
        self.edit = edit
        self.field = field
        _text = State(initialValue: session[keyPath: edit].draft ?? "")
    }

    var body: some View {
        field($text)
            .onChange(of: text) { _, new in
                if session[keyPath: edit].draft != nil { session[keyPath: edit].draft = new }
            }
    }
}
