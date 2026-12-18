import Foundation
import GanchoDesign
import GanchoKit
import SwiftUI

/// Explicit iOS editor for a text-backed clip. The bound durable value changes
/// only after Save succeeds; Cancel and failed writes leave history untouched.
struct ClipTextEditor: View {
    @Binding var text: String
    let kind: ClipContentKind
    let onSave: @MainActor (String) async -> Bool

    @State private var draft: String
    @State private var isEditing = false
    @State private var isSaving = false
    @State private var saveFailed = false
    @State private var showsRawMarkdown = false

    init(
        text: Binding<String>, kind: ClipContentKind, startsEditing: Bool = false,
        onSave: @escaping @MainActor (String) async -> Bool
    ) {
        _text = text
        self.kind = kind
        self.onSave = onSave
        _draft = State(initialValue: text.wrappedValue)
        _isEditing = State(initialValue: startsEditing)
    }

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
        .onChange(of: text) { _, newText in
            guard !isEditing else { return }
            draft = newText
            showsRawMarkdown = false
        }
    }

    private var editor: some View {
        Group {
            TextEditor(text: $draft)
                .font(kind == .code ? .body.monospaced() : .body)
                .frame(minHeight: 220)
                .accessibilityIdentifier("detail-content-field")
            if isBlank {
                Text("Content can’t be empty.")
                    .font(.caption)
                    .foregroundStyle(GanchoTokens.Palette.danger)
            } else if saveFailed {
                Text("Couldn’t save the content.")
                    .font(.caption)
                    .foregroundStyle(GanchoTokens.Palette.danger)
            }
            HStack {
                Button("Cancel") { cancel() }
                    .disabled(isSaving)
                    .accessibilityIdentifier("detail-cancel-content")
                Spacer()
                Button("Save") { save() }
                    .ganchoButtonStyle(.secondary)
                    .disabled(isSaving || isBlank)
                    .accessibilityIdentifier("detail-save-content")
            }
        }
    }

    private var isBlank: Bool {
        draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var displayText: String {
        text.count > 8000 ? String(text.prefix(8000)) + "\n…" : text
    }

    private func beginEditing() {
        draft = text
        saveFailed = false
        isEditing = true
    }

    private func save() {
        guard !isSaving, !isBlank else { return }
        isSaving = true
        saveFailed = false
        let pending = draft
        Task {
            let saved = await onSave(pending)
            isSaving = false
            guard saved else {
                saveFailed = true
                return
            }
            text = pending
            draft = pending
            isEditing = false
            showsRawMarkdown = false
        }
    }

    private func cancel() {
        draft = text
        saveFailed = false
        isEditing = false
    }
}
