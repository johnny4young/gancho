import Foundation
import GanchoDesign
import GanchoKit
import SwiftUI

/// Explicit iOS editor for a text-backed clip. The bound durable value changes
/// only after Save succeeds; Cancel and failed writes leave history untouched.
struct ClipTextEditor: View {
    @Binding var text: String
    /// Non-nil while editing. The caller keeps it, so it outlives this view.
    @Binding var draft: String?
    let kind: ClipContentKind
    let onSave: @MainActor (String) async -> Bool

    @State private var isSaving = false
    @State private var saveFailed = false
    @State private var showsRawMarkdown = false

    private var isEditing: Bool { draft != nil }
    private var draftText: Binding<String> {
        Binding(get: { draft ?? "" }, set: { if draft != nil { draft = $0 } })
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
        .onChange(of: text) { _, _ in
            guard !isEditing else { return }
            showsRawMarkdown = false
        }
    }

    private var editor: some View {
        Group {
            TextEditor(text: draftText)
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
        (draft ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var displayText: String {
        text.count > 8000 ? String(text.prefix(8000)) + "\n…" : text
    }

    private func beginEditing() {
        saveFailed = false
        draft = text
    }

    private func save() {
        guard !isSaving, !isBlank, let pending = draft else { return }
        isSaving = true
        saveFailed = false
        Task {
            let saved = await onSave(pending)
            isSaving = false
            guard saved else {
                saveFailed = true
                return
            }
            text = pending
            draft = nil
            showsRawMarkdown = false
        }
    }

    private func cancel() {
        saveFailed = false
        draft = nil
    }
}
