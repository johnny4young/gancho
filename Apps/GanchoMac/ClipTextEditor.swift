import Foundation
import GanchoDesign
import GanchoKit
import SwiftUI

/// Explicit editor for a text-backed clip. The binding changes only after the
/// durable Save callback succeeds; typing and Cancel never mutate history.
struct ClipTextEditor: View {
    @Binding var text: String
    let kind: ClipContentKind
    /// The host already shows the content (a link hero): keep only the Edit
    /// affordance until editing starts.
    let readViewHidden: Bool
    /// A merged clip's parts, shown one per block while reading.
    let parts: [String]?
    /// Optional height cap; nil lets the enclosing peek ScrollView scroll cleanly.
    let maxHeight: CGFloat?
    let onEditingChanged: @MainActor (Bool) -> Void
    let onSave: @MainActor (String) async -> Bool

    @State private var draft: String
    @State private var isEditing = false
    @State private var isSaving = false
    @State private var saveFailed = false
    @State private var isActive = false
    @State private var showsRawMarkdown = false
    @FocusState private var isEditorFocused: Bool

    init(
        text: Binding<String>, kind: ClipContentKind, readViewHidden: Bool = false,
        parts: [String]? = nil, maxHeight: CGFloat? = nil,
        onEditingChanged: @escaping @MainActor (Bool) -> Void,
        onSave: @escaping @MainActor (String) async -> Bool
    ) {
        _text = text
        self.kind = kind
        self.readViewHidden = readViewHidden
        self.parts = parts
        self.maxHeight = maxHeight
        self.onEditingChanged = onEditingChanged
        self.onSave = onSave
        _draft = State(initialValue: text.wrappedValue)
    }

    var body: some View {
        let renderedText = displayText
        let hasTable =
            !readViewHidden && parts == nil
            && MarkdownTableParser.hasPreviewableTable(in: renderedText, kind: kind)
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
            HStack(spacing: GanchoTokens.Spacing.xs) {
                Spacer(minLength: 0)
                if !isEditing {
                    if hasTable {
                        MarkdownPreviewToggleButton(
                            showsRaw: $showsRawMarkdown,
                            identifier: "preview-markdown-toggle")
                    }
                    Button("Edit", systemImage: "pencil") { beginEditing() }
                        .ganchoTextButton()
                        .accessibilityLabel(Text("Edit content"))
                        .accessibilityIdentifier("preview-edit-content")
                }
            }

            if isEditing {
                editor
            } else if let parts, !readViewHidden {
                if let maxHeight {
                    ScrollView { PeekMergedParts(parts: parts, kind: kind) }
                        .frame(maxHeight: maxHeight)
                } else {
                    PeekMergedParts(parts: parts, kind: kind)
                }
            } else if !readViewHidden {
                if let maxHeight {
                    ScrollView {
                        ClipTextReadBody(
                            text: renderedText, kind: kind, showsRaw: showsRawMarkdown,
                            hasMarkdownTable: hasTable, identifier: "preview-content")
                    }
                    .frame(maxHeight: maxHeight)
                } else {
                    ClipTextReadBody(
                        text: renderedText, kind: kind, showsRaw: showsRawMarkdown,
                        hasMarkdownTable: hasTable, identifier: "preview-content")
                }
            }
        }
        .onChange(of: text) { _, newText in
            guard !isEditing else { return }
            draft = newText
        }
        .onAppear { isActive = true }
        .onDisappear {
            isActive = false
            if isEditing { onEditingChanged(false) }
        }
    }

    private var editor: some View {
        let shape = RoundedRectangle(cornerRadius: GanchoTokens.Radius.md, style: .continuous)
        return VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
            TextEditor(text: $draft)
                .panelFont(.body, design: kind == .code ? .monospaced : .default)
                .scrollContentBackground(.hidden)
                .focused($isEditorFocused)
                .accessibilityLabel(Text("Clip content"))
                .accessibilityIdentifier("preview-content-field")
                .frame(minHeight: 160, maxHeight: max(240, maxHeight ?? 360))
                .padding(GanchoTokens.Spacing.xxs)
                .background(GanchoTokens.Palette.controlFill, in: shape)
                .clipShape(shape)
                .overlay(
                    shape.strokeBorder(
                        GanchoTokens.Palette.hairline2, lineWidth: GanchoTokens.Stroke.hairline
                    )
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                )
                .ganchoFocusRing(isEditorFocused, cornerRadius: GanchoTokens.Radius.md)
            if isBlank {
                Text("Content can’t be empty.")
                    .panelFont(.caption)
                    .foregroundStyle(GanchoTokens.Palette.danger)
            } else if saveFailed {
                Text("Couldn’t save the content.")
                    .panelFont(.caption)
                    .foregroundStyle(GanchoTokens.Palette.danger)
            }
            HStack {
                Spacer(minLength: 0)
                Button("Cancel") { cancel() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSaving)
                    .accessibilityIdentifier("preview-cancel-content")
                Button("Save") { save() }
                    .ganchoButtonStyle(.primary)
                    .disabled(isSaving || isBlank)
                    .accessibilityIdentifier("preview-save-content")
            }
        }
    }

    private var isBlank: Bool {
        draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var displayText: String {
        text.count > 4000 ? String(text.prefix(4000)) + "\n…" : text
    }

    private func beginEditing() {
        draft = text
        saveFailed = false
        onEditingChanged(true)
        isEditing = true
        Task { @MainActor in
            await Task.yield()
            guard isEditing else { return }
            isEditorFocused = true
        }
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
            // Selection can move while the durable write is in flight. A
            // replaced editor must never publish its old draft into the new
            // clip's binding.
            guard isActive else { return }
            text = pending
            draft = pending
            isEditorFocused = false
            isEditing = false
            showsRawMarkdown = false
            onEditingChanged(false)
        }
    }

    private func cancel() {
        draft = text
        saveFailed = false
        isEditorFocused = false
        isEditing = false
        onEditingChanged(false)
    }
}

/// Read-only peek preview with an inline Raw/Preview toggle when a GFM table is present.
struct ClipReadOnlyTextPreview: View {
    let text: String
    let kind: ClipContentKind
    var maxHeight: CGFloat?

    @State private var showsRawMarkdown = false

    var body: some View {
        let hasTable = MarkdownTableParser.hasPreviewableTable(in: text, kind: kind)
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
            if hasTable {
                HStack(spacing: GanchoTokens.Spacing.xs) {
                    Spacer(minLength: 0)
                    MarkdownPreviewToggleButton(
                        showsRaw: $showsRawMarkdown,
                        identifier: "preview-markdown-toggle")
                }
            }
            if let maxHeight {
                ScrollView {
                    ClipTextReadBody(
                        text: text, kind: kind, showsRaw: showsRawMarkdown,
                        hasMarkdownTable: hasTable)
                }
                .frame(maxHeight: maxHeight)
            } else {
                ClipTextReadBody(
                    text: text, kind: kind, showsRaw: showsRawMarkdown,
                    hasMarkdownTable: hasTable)
            }
        }
    }
}

/// Shared read-only text body for `ClipPeek` and `ClipTextEditor`, rendering
/// GFM Markdown tables structurally while preserving syntax highlighting for code.
struct ClipTextReadBody: View {
    let text: String
    let kind: ClipContentKind
    var showsRaw = false
    var hasMarkdownTable: Bool?
    var identifier: String?

    var body: some View {
        if let identifier {
            content.accessibilityIdentifier(identifier)
        } else {
            content
        }
    }

    @ViewBuilder private var content: some View {
        let rendersTable =
            !showsRaw
            && (hasMarkdownTable ?? MarkdownTableParser.hasPreviewableTable(in: text, kind: kind))
        if rendersTable {
            MarkdownPreviewView(text: text)
        } else {
            Text(highlighted)
                .panelFont(.body, design: kind == .code ? .monospaced : .default)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
    }

    private var highlighted: AttributedString {
        guard kind == .code, text.count <= 20_000 else {
            return AttributedString(text)
        }
        return GanchoTokens.Syntax.highlighted(text)
    }
}
