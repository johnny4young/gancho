import ClipboardCore
import GanchoAI
import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WidgetKit

/// Full-screen, pinch-zoomable view of an image clip — the in-list preview caps
/// at 340pt, too small to read a screenshot's text. Loads the full image (not
/// the thumbnail) so zooming stays sharp.
struct FullScreenImageView: View {
    @Environment(IOSAppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let item: ClipItem
    @State private var image: Image?

    var body: some View {
        NavigationStack {
            Group {
                if let image {
                    ZoomableImageView(image: image)
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task {
            if case .binary(let data, _)? = try? await model.store.content(for: item.id),
                let uiImage = UIImage(data: data)
            {
                image = Image(uiImage: uiImage)
            }
        }
    }
}

/// Pinch + double-tap zoom over a static image. Plain SwiftUI gestures keep it
/// dependency-free; double-tap toggles a 2.5× zoom for one-handed reading.
private struct ZoomableImageView: View {
    let image: Image
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1

    var body: some View {
        image
            .resizable()
            .scaledToFit()
            .scaleEffect(scale)
            .gesture(
                MagnifyGesture()
                    .onChanged { scale = max(1, min(6, lastScale * $0.magnification)) }
                    .onEnded { _ in lastScale = scale }
            )
            .onTapGesture(count: 2) {
                withAnimation(GanchoMotion.quick(reduceMotion: GanchoMotion.systemReducesMotion)) {
                    scale = scale > 1 ? 1 : 2.5
                    lastScale = scale
                }
            }
    }
}

/// Per-kind detail: a colour or an image fills the top as the hero, then
/// provenance, the title, the content (a link as its own hero), Board ·
/// Snippet, smart actions and boards. Copy and Pin · Share · Delete stay docked.
struct ClipDetailView: View {
    @Environment(IOSAppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let item: ClipItem
    /// Shows ⌘⏎ on Copy where a hardware keyboard can press it.
    var showsCopyShortcut = false
    /// The hero lifts into another app; only the iPad has one beside Gancho.
    var allowsDragOut = false
    /// Closes a peek; the bar shows Done only when set.
    var onDone: (() -> Void)?
    /// Notified right when the user deletes this clip so owning shells drop
    /// selection and any cached deep-link snapshot immediately.
    var onDelete: ((UUID) -> Void)?
    @State var fullText = ""
    @State var hasLoadedFullText = false
    @State var showsRawMarkdown = false
    /// Non-nil only when the durable payload is plain text and policy permits
    /// editing. Binary/rich/file/sensitive rows remain read-only.
    @State var editableText: String?
    @State var actionResult: String?
    @State var actionError: LocalizedStringResource?
    @State var boardIDs: Set<UUID> = []
    @State var smartResult: String?
    @Environment(\.scenePhase) private var scenePhase
    @State var translationTargets: [TranslationDestination] = []
    @State var translationFailed = false
    /// A failed Smart Paste shows a note; it is never a result to copy.
    @State var smartPasteFailed = false
    @State var translationRefresh = 0
    @State var translationTask: Task<Void, Never>?
    @State var translationRequestID = UUID()
    @State var isThinking = false
    /// Sensitive clips stay masked until the user taps Reveal (the design's
    /// secret peek); never auto-revealed.
    @State var revealed = false
    /// Whether the move-to-board sheet (Board, or + Add) is open.
    @State var showMoveSheet = false
    /// Whether the tapped image is open full-screen for pinch-zoom (screenshots
    /// are often small text the 340pt preview can't make legible).
    @State var showFullImage = false
    /// The board auto-board thinks this clip belongs to (a suggestion, never
    /// auto-filed); nil until computed or once accepted/dismissed.
    @State var suggestedBoard: Pinboard?
    /// Whether this clip is already a snippet, for the Snippet button's state.
    @State var isSnippet = false
    /// A link shows as its hero until the user asks to edit its text.
    @State var editingLink = false
    /// Held-back lines of the image's text the user revealed, by index.
    @State var ocrRevealed: Set<Int> = []
    @State var ocrCopiedLine: Int?
    @State var ocrLinks: [Int: URL] = [:]
    /// Live replacement after "Not a secret" or "Mark as secret".
    @State var updatedItem: ClipItem?
    @State var confirmsNotSecret = false
    @State var detectedSecretCategory: SensitiveDataDetector.Category?

    /// The locally updated copy until the caller passes a newer item.
    var activeItem: ClipItem {
        guard let updatedItem, updatedItem.updatedAt >= item.updatedAt else { return item }
        return updatedItem
    }

    /// Text-like clips (not image / file / colour) — what snippets, Smart Paste
    /// and most dev actions apply to.
    var isTextLike: Bool {
        activeItem.kind != .image && activeItem.kind != .fileReference && activeItem.kind != .color
    }

    /// Includes malformed legacy/sync rows whose kind is intrinsically masked
    /// even when their `isSensitive` metadata is false.
    var requiresMasking: Bool {
        ClipSafePresentation.requiresMasking(activeItem)
    }

    /// Smart Paste fits text clips only and never a masked secret. Model-backed
    /// rewrites need Apple Intelligence, but deterministic PII redaction remains
    /// available whenever the user kept the Smart Paste toggle on.
    var canSmartPaste: Bool {
        model.smartPasteAvailable && hasLoadedFullText && !requiresMasking && isTextLike
    }

    /// The boards this clip currently belongs to — shown as chips in the peek.
    var currentBoards: [Pinboard] {
        model.boards.filter { boardIDs.contains($0.id) }
    }

    /// A link that isn't masked shows as its hero instead of a text block.
    var linkParts: ClipLinkParts? {
        activeItem.kind == .url && !requiresMasking
            ? ClipLinkParts(text: fullText.isEmpty ? activeItem.preview : fullText) : nil
    }

    /// A colour clip's value, when it parses and isn't masked.
    var colorValue: ColorValue? {
        activeItem.kind == .color && !requiresMasking ? ColorValue.parse(activeItem.preview) : nil
    }

    /// A colour hero runs under the bar, so the bar takes the appearance
    /// whose glass and glyphs read on that fill.
    var heroChromeScheme: ColorScheme? {
        colorValue.map { ContrastingForeground.scheme(on: Color.Resolved($0)) }
    }

    var heroImage: Image? {
        guard item.kind == .image, !requiresMasking else { return nil }
        return model.detailImages.cached(for: item) ?? model.thumbnails.cached(for: item)
    }

    var body: some View {
        let chromeScheme = heroChromeScheme
        return GeometryReader { proxy in
            VStack(spacing: 0) {
                // A share of the height, so a medium sheet keeps its list.
                hero(maxHeight: proxy.size.height * 0.42)
                detailList
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { actionBar }
        .navigationTitle(Text(verbatim: ""))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(chromeScheme, for: .navigationBar)
        .toolbar {
            if let onDone {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDone)
                        .tint(chromeScheme.map { $0 == .dark ? Color.white : .black })
                }
            }
        }
        .sheet(isPresented: $showMoveSheet) {
            MoveToBoardSheet(item: item)
        }
        .fullScreenCover(isPresented: $showFullImage) {
            FullScreenImageView(item: item).environment(model)
        }
        .onChange(of: showMoveSheet) { _, open in
            if !open {
                Task { boardIDs = await model.boardMembership(for: item) }
            }
        }
        .task(id: translationAvailabilityRequest) { await refreshTranslationTargets() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { translationRefresh += 1 }
            if phase == .background { ocrRevealed = [] }
        }
        .onDisappear {
            translationTask?.cancel()
            if !showFullImage, !showMoveSheet { model.endImageText(for: item.id) }
        }
        .task(id: item.id) { model.readImageText(item) }
        .onChange(of: model.manualOCR.requestID) { _, _ in
            ocrRevealed = []
            ocrCopiedLine = nil
        }
        .onChange(of: model.manualOCR.state, initial: true) { _, state in
            ocrLinks = state == .ready ? ImageTextLineStyle.links(in: model.manualOCR.lines) : [:]
        }
        .onChange(of: fullText) { _, _ in
            translationTargets = []
            translationTask?.cancel()
            translationRequestID = UUID()
            isThinking = false
            translationFailed = false
            smartPasteFailed = false
            actionError = nil
        }
        // Call sites also reset identity with `.id(item.id)`; this keeps a
        // revealed secret or a draft from carrying over if one ever doesn't.
        .onChange(of: item.id) { _, _ in
            updatedItem = nil
            detectedSecretCategory = nil
            revealed = false
            showsRawMarkdown = false
            editableText = nil
            actionResult = nil
            smartResult = nil
            translationTask?.cancel()
            translationRequestID = UUID()
            isThinking = false
            translationFailed = false
            smartPasteFailed = false
            actionError = nil
        }
        .task(
            id: ContentRequest(
                clipID: activeItem.id, revealed: revealed, isSensitive: activeItem.isSensitive)
        ) {
            let store = model.store
            let payload = await ClipPreviewLoader().load(
                activeItem, revealMaskedContent: revealed
            ) { id in
                try await store.content(for: id)
            }
            guard !Task.isCancelled else { return }
            switch payload {
            case .text(let text):
                fullText = text
                hasLoadedFullText = true
                if !requiresMasking, activeItem.kind.allowsTextEditing {
                    editableText = text
                }
            case .masked, .binary, .fileReferences, .unavailable:
                fullText = ""
                hasLoadedFullText = false
                editableText = nil
            }
        }
        .task(id: ClipContentVersion(activeItem)) {
            guard activeItem.isSensitive else {
                detectedSecretCategory = nil
                return
            }
            let category = await model.detectedSecretCategory(for: activeItem)
            guard !Task.isCancelled else { return }
            detectedSecretCategory = category
        }
        .task(id: ClipContentVersion(item)) { await model.detailImages.ensureLoaded(item) }
        .task(id: item.id) {
            await model.refreshBoards()
            boardIDs = await model.boardMembership(for: item)
        }
        .task(id: item.id) { suggestedBoard = await model.suggestedBoard(for: item) }
        .task(id: item.id) { isSnippet = await model.isSnippet(item) }
        // Presented as a peek: medium shows provenance, the title, the content
        // and Copy; drag up to the large detent for actions and boards.
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var detailList: some View {
        List {
            if colorValue == nil { provenanceRow }
            ClipTitleEditor(title: activeItem.title, prominent: true) { title in
                await model.updateClipTitle(activeItem, title: title)
            }
            .id(item.id)
            if let colorValue { colorFormats(colorValue) }
            if let linkParts, !editingLink {
                linkHero(linkParts)
            } else if colorValue != nil {
                // The hero and the format rows already show the value.
            } else if editableText != nil {
                ClipTextEditor(
                    text: editableTextBinding, kind: activeItem.kind, startsEditing: editingLink
                ) { text in
                    let saved = await model.updateClipText(activeItem, text: text)
                    if saved { editingLink = false }
                    return saved
                }
                .id(item.id)
            } else {
                contentSection
            }
            if let board = suggestedBoard { suggestionRow(board) }
            actionsSection
            ClipImageTextSection(
                item: item, revealed: $ocrRevealed, copiedLine: ocrCopiedLine, links: ocrLinks,
                onLine: tapRecognizedLine)
            smartActionsSection
            boardsSection
        }
        .listSectionSpacing(.compact)
    }

    private var editableTextBinding: Binding<String> {
        Binding(
            get: { editableText ?? fullText },
            set: { newText in
                editableText = newText
                fullText = newText
            })
    }

    /// The clip itself: text, or a masked secret kept behind Reveal. An image
    /// with its picture loaded is the hero instead.
    @ViewBuilder private var contentSection: some View {
        if heroImage == nil { textContentSection }
    }

    private var textContentSection: some View {
        Section {
            if requiresMasking, !revealed {
                Text(ClipSafePresentation.masked)
                    .font(activeItem.kind == .code ? .body.monospaced() : .body)
                    .foregroundStyle(.secondary)
                if let detectedSecretCategory {
                    Text(
                        "Detected as \(Text(LocalizedStringKey(detectedSecretCategory.title)))"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("detail-secret-reason")
                }
                Button("Reveal", systemImage: "eye") { revealed = true }
                    .accessibilityIdentifier("detail-reveal")
                if activeItem.isSensitive, activeItem.kind != .image {
                    Button("Not a secret", systemImage: "lock.open") { confirmsNotSecret = true }
                        .accessibilityIdentifier("detail-not-secret")
                }
            } else if requiresMasking, !hasLoadedFullText {
                ProgressView()
                Button("Hide", systemImage: "eye.slash") { revealed = false }
                    .foregroundStyle(.secondary)
            } else {
                // A very long Text inside a List row fails to lay out on iOS
                // (the detail came up blank). Cap what we render; the whole clip
                // is still available via Copy.
                let fallback = requiresMasking ? ClipSafePresentation.masked : activeItem.preview
                let body = fullText.isEmpty ? fallback : fullText
                let displayBody = ClipTextPreview.truncated(body, limit: 8_000)
                let hasTable =
                    !requiresMasking
                    && MarkdownTableParser.hasPreviewableTable(
                        in: displayBody, kind: activeItem.kind)
                if hasTable {
                    HStack {
                        Spacer(minLength: 0)
                        MarkdownPreviewToggleButton(
                            showsRaw: $showsRawMarkdown,
                            identifier: "detail-markdown-toggle"
                        )
                        .buttonStyle(.borderless)
                    }
                }
                if hasTable, !showsRawMarkdown {
                    MarkdownPreviewView(text: displayBody)
                        .accessibilityIdentifier("detail-content")
                } else {
                    Text(displayBody)
                        .font(activeItem.kind == .code ? .body.monospaced() : .body)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("detail-content")
                }
                if requiresMasking {
                    Button("Hide", systemImage: "eye.slash") {
                        fullText = ""
                        hasLoadedFullText = false
                        revealed = false
                    }
                    .foregroundStyle(.secondary)
                    if activeItem.isSensitive, activeItem.kind != .image {
                        Button("Not a secret", systemImage: "lock.open") {
                            confirmsNotSecret = true
                        }
                        .accessibilityIdentifier("detail-not-secret")
                    }
                }
            }
        }
        .confirmationDialog("Treat this clip as not a secret?", isPresented: $confirmsNotSecret) {
            Button("Not a secret") {
                Task {
                    if let updated = await model.markNotSecret(activeItem) {
                        updatedItem = updated
                        revealed = false
                    }
                }
            }
            .accessibilityIdentifier("detail-not-secret-confirm")
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It will sync, and copies of the same text won’t be masked.")
        }
    }

    func markClipAsSecret() {
        Task { @MainActor in
            if let updated = await model.markSecret(activeItem) {
                updatedItem = updated
                editableText = nil
                editingLink = false
                showsRawMarkdown = false
                revealed = false
                fullText = ""
                hasLoadedFullText = false
            }
        }
    }
}

/// What the detail's content load depends on: a new clip, a reveal toggle, or
/// demotion out of sensitivity.
private struct ContentRequest: Hashable {
    let clipID: UUID
    let revealed: Bool
    let isSensitive: Bool
}
