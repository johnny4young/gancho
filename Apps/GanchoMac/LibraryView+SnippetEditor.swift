import AppKit
import ClipboardCore
import GanchoAI
import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

// The snippet editor pane — split from `LibraryView` so the file stays
// within the length budget; it reads the view's editor state directly.
extension LibraryView {
    // MARK: - Snippet editor

    @ViewBuilder private var draftNotices: some View {
        if draft.requiresRecovery {
            VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
                Label(
                    "The original snippet was removed. Your draft is still here.",
                    systemImage: "exclamationmark.triangle")
                HStack {
                    Button("Save as new snippet") { recoverDraft() }
                        .accessibilityIdentifier("snippet-recover-button")
                    Button("Discard draft", role: .destructive) { discardDraft() }
                        .accessibilityIdentifier("snippet-discard-button")
                }
            }
            .padding(GanchoTokens.Spacing.sm)
            .background(GanchoTokens.Palette.controlFill, in: roundedCard)
            .overlay(
                roundedCard.strokeBorder(
                    GanchoTokens.Palette.hairline2, lineWidth: GanchoTokens.Stroke.hairline
                )
                .allowsHitTesting(false)
            )
            .accessibilityElement(children: .contain)
        }
        if draftIsProtected {
            Label("Protected content cannot be saved as a snippet.", systemImage: "lock")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("snippet-protected-notice")
        }
    }

    func snippetEditor(_ snippet: ClipItem) -> some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.sm) {
            draftNotices
            TextField("Snippet title", text: $draft.edited.title)
                .textFieldStyle(.plain)
                .font(.title2.weight(.semibold))
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .ganchoFocusRing(focusedField == .title, cornerRadius: GanchoTokens.Radius.sm)
                .focused($focusedField, equals: .title)
                .onSubmit { save() }
                .accessibilityLabel(Text("Snippet title"))
                .accessibilityIdentifier("snippet-title")

            HStack(spacing: GanchoTokens.Spacing.xs) {
                kindPill(snippet.kind)
                keywordField
                Spacer(minLength: 0)
                literalTextToggle
            }

            SyntaxTextView(
                text: $draft.edited.body,
                highlightsPlaceholders: !draft.edited.isLiteralText,
                handle: snippetBodyEditor
            )
            .frame(minHeight: 220)
            .clipShape(roundedCard)
            .overlay(
                roundedCard.strokeBorder(
                    GanchoTokens.Palette.hairline2, lineWidth: GanchoTokens.Stroke.hairline
                )
                .allowsHitTesting(false)
            )

            snippetHelpText

            if !draft.edited.isLiteralText {
                let fields = SnippetTemplate.fields(in: draft.edited.body)
                if !fields.isEmpty {
                    fieldStrip(fields)
                }

                InsertPlaceholderChips(editor: snippetBodyEditor)
            }

            snippetFooter(for: snippet)
        }
        .padding(GanchoTokens.Spacing.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            // ⌘S saves without leaving the editor; as a command it beats the
            // text view's own key handling.
            Button("") { save() }
                .keyboardShortcut("s", modifiers: .command)
                .opacity(0)
                .accessibilityHidden(true)
        }
        .disabled(draft.requiresRecovery && isSavingDraft)
        .onChange(of: draft.edited) { _, _ in draftIsProtected = false }
        .onChange(of: focusedField) { previous, _ in
            // Commit a rename or keyword edit the moment focus leaves the field —
            // no need to hunt for Save for those quick edits.
            if previous == .title || previous == .keyword { save() }
        }
    }

    private var literalTextToggle: some View {
        Toggle(
            "Literal text",
            isOn: Binding(
                get: { draft.edited.isLiteralText },
                set: { next in
                    guard next != draft.edited.isLiteralText else { return }
                    draft.edited.isLiteralText = next
                    save()
                })
        )
        .toggleStyle(.switch)
        .controlSize(.small)
        .font(.caption)
        .foregroundStyle(GanchoTokens.Palette.ink2)
        .accessibilityIdentifier("snippet-literal-toggle")
    }

    private var snippetHelpText: some View {
        Group {
            if draft.edited.isLiteralText {
                Text(
                    // swiftlint:disable:next line_length
                    "Type the keyword in the panel to insert this snippet. Text is pasted verbatim without filling placeholders."
                )
            } else {
                Text(
                    // swiftlint:disable:next line_length
                    "Type the keyword in the panel to insert this snippet. Add {field} placeholders to fill in before pasting."
                )
            }
        }
        .font(.caption2)
        .foregroundStyle(GanchoTokens.Palette.ink3)
    }

    func kindPill(_ kind: ClipContentKind) -> some View {
        Label(LocalizedStringKey(kind.rawValue), systemImage: kind.symbolName)
            .font(.caption.weight(.medium))
            .foregroundStyle(GanchoTokens.Palette.ink2)
            .padding(.horizontal, GanchoTokens.Spacing.xs)
            .padding(.vertical, GanchoTokens.Spacing.xxs)
            .background(GanchoTokens.Palette.controlFill, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(
                        GanchoTokens.Palette.hairline, lineWidth: GanchoTokens.Stroke.hairline
                    )
                    .allowsHitTesting(false)
            )
            .accessibilityIdentifier("snippet-kind")
    }

    private var keywordField: some View {
        HStack(spacing: 4) {
            Image(systemName: "bolt.fill")
                .font(.caption2)
                .foregroundStyle(GanchoTokens.Palette.ink2)
                .accessibilityHidden(true)
            TextField("Keyword", text: $draft.edited.keyword)
                .textFieldStyle(.plain)
                .font(.callout.monospaced())
                .frame(maxWidth: 160)
                .focused($focusedField, equals: .keyword)
                .onSubmit { save() }
                .accessibilityLabel(Text("Snippet keyword"))
                .accessibilityHint(Text("Triggers on this keyword in the panel"))
                .accessibilityIdentifier("snippet-keyword")
        }
        .padding(.horizontal, GanchoTokens.Spacing.xs)
        .padding(.vertical, GanchoTokens.Spacing.xxs)
        .background(GanchoTokens.Palette.controlFill, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(
                    GanchoTokens.Palette.hairline2, lineWidth: GanchoTokens.Stroke.hairline
                )
                .allowsHitTesting(false)
        )
        .ganchoFocusRing(focusedField == .keyword, cornerRadius: 999)
    }

    func fieldStrip(_ fields: [SnippetTemplate.Field]) -> some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xxs) {
            Text("Fields").font(.caption2).foregroundStyle(.secondary)
            HStack(spacing: GanchoTokens.Spacing.xxs) {
                ForEach(fields) { field in
                    Text(verbatim: "{\(field.name)}")
                        .font(.caption.monospaced())
                        .padding(.horizontal, GanchoTokens.Spacing.xs)
                        .padding(.vertical, 2)
                        .ganchoTintedPill(GanchoTokens.Palette.kindTint(for: .code), wash: 0.15)
                }
            }
        }
    }

    func snippetFooter(for snippet: ClipItem) -> some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.sm) {
            HStack(spacing: GanchoTokens.Spacing.md) {
                Label(
                    "Created \(snippet.createdAt.formatted(date: .abbreviated, time: .omitted))",
                    systemImage: "clock"
                )
                Label("\(draft.edited.body.count) characters", systemImage: "text.alignleft")
                if snippet.uses > 0 {
                    Label("\(snippet.uses) uses", systemImage: "arrow.up.right")
                }
                Spacer(minLength: 0)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)

            HStack(spacing: GanchoTokens.Spacing.xs) {
                ActionButton(
                    "Move to history", systemImage: "arrow.uturn.backward",
                    identifier: "snippet-demote"
                ) {
                    demote()
                }
                .disabled(draft.isMissing)
                Spacer(minLength: 0)
                ActionButton("Copy", systemImage: "doc.on.doc", identifier: "snippet-copy") {
                    let body = draft.edited.body
                    let parts = snippet.parts?.kept(from: draft.stored.body, in: body)
                    model.copyText(body, parts: parts ?? [])
                }
                ActionButton("Save", systemImage: "checkmark", identifier: "snippet-save") {
                    save()
                }
                .disabled(draft.isMissing)
                #if DEBUG
                    if CommandLine.arguments.contains("-ui-test-snippet-deletion"),
                        CommandLine.arguments.contains("-use-temp-durable-store"),
                        AppModel.uiTestDefaultsSuiteName() != nil
                    {
                        Button("Remove test source") { simulateSnippetDeletion(id: snippet.id) }
                            .accessibilityIdentifier("snippet-delete-source-button")
                    }
                #endif
            }
        }
    }
}
