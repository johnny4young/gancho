import ClipboardCore
import GanchoAI
import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WidgetKit

struct CaptureView: View {
    @Environment(IOSAppModel.self) var model
    @Binding var openClipID: UUID?
    let session: OpenClipSession?
    /// One sheet at a time; see `CaptureShell`.
    @Binding var activeSheet: CaptureSheet?
    var searchFocused: FocusState<Bool>.Binding
    let scrollAnchor: HistoryScrollAnchor
    @State private var showNewBoard = false
    @State private var newBoardName = ""
    @State private var renameTarget: Pinboard?
    @State private var renameField = ""
    @State private var boardPendingDeletion: Pinboard?
    @State private var answer: IOSAppModel.ClipboardAnswer?
    @State private var isAsking = false
    @State private var askTask: Task<Void, Never>?

    private var path: Binding<[UUID]> {
        Binding(get: { openClipID.map { [$0] } ?? [] }, set: { openClipID = $0.last })
    }

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: path) {
            VStack(spacing: 0) {
                boardRail
                HistoryFilterChipsRow()
                List { homeRows }
                    .listStyle(.plain)
                    .environment(\.defaultMinListHeaderHeight, 0)
                    .scrollContentBackground(.hidden)
                    .restoresScroll(from: scrollAnchor, firstID: model.visibleClips.first?.id)
                    .searchable(text: $model.query, prompt: Text("Search your clipboard"))
                    .searchFocused(searchFocused)
                    .onChange(of: model.query) { _, _ in
                        askTask?.cancel()
                        askTask = nil
                        isAsking = false
                        answer = nil
                        Task { await model.search() }
                    }
                    .onChange(of: model.kindFilter) { _, _ in
                        Task { await model.search() }
                    }
                    .onChange(of: model.kindGroup) { _, _ in
                        Task { await model.search() }
                    }
                    .onChange(of: model.selectedSourceAppBundleID) { _, _ in
                        Task { await model.search() }
                    }
                    .navigationTitle("Gancho")
                    .navigationSubtitle(
                        model.activeScopeCount.map { Text("\($0) clips") }
                            ?? Text(verbatim: "")
                    )
                    // iPadOS docks search in the bar, which clips a large title.
                    .toolbarTitleDisplayMode(
                        UIDevice.current.userInterfaceIdiom == .pad ? .inline : .automatic
                    )
                    .navigationDestination(for: UUID.self) { id in
                        ClipDetailDestination(
                            session: session ?? OpenClipSession(clipID: id),
                            activeSheet: $activeSheet
                        )
                        .id(id)
                    }
                    .toolbar {
                        CaptureToolbar(layout: .compact, model: model, activeSheet: $activeSheet)
                    }
                    .alert("New board", isPresented: $showNewBoard) {
                        TextField("Board name", text: $newBoardName)
                        Button("Cancel", role: .cancel) {}
                        Button("Create") { model.createBoard(named: newBoardName) }
                            .disabled(BoardsController.boardName(newBoardName) == nil)
                    }
                    .alert("Rename board", isPresented: renamePresented) {
                        TextField("Board name", text: $renameField)
                        Button("Cancel", role: .cancel) {}
                        Button("Rename") {
                            if let renameTarget {
                                model.renameBoard(renameTarget, name: renameField)
                            }
                        }
                        .disabled(BoardsController.boardName(renameField) == nil)
                    }
                    .refreshable { await model.forceSync() }
                    .task {
                        model.tracksScopeCounts = true
                        await model.refreshScopeCounts()
                    }
                    .accessibilityIdentifier("capture-screen")
                    .reuseSuggestionInset()
                    .deletionUndoInset()
            }
            .background(GanchoTokens.Palette.listSurface.ignoresSafeArea())
        }
        .confirmationDialog(
            "Delete this board?",
            isPresented: Binding(
                get: { boardPendingDeletion != nil },
                set: { if !$0 { boardPendingDeletion = nil } }),
            presenting: boardPendingDeletion
        ) { board in
            Button("Delete board", role: .destructive) { model.deleteBoard(board) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Your clips stay in history — only the board is removed.")
        }
    }

    /// Rows straight on the graphite, with hairlines only between rows. The
    /// Ask row sets its own fill, so it stays outside the clear one.
    private var homeRows: some View {
        Group {
            statusSections.listRowBackground(Color.clear)
            askSection
            historySections.listRowBackground(Color.clear)
        }
        .listSectionSeparator(.hidden)
    }

    @ViewBuilder private var statusSections: some View {
        if model.storageIsEphemeral { StorageWarningSection() }
        syncStatusSection
        PasteboardSection(horizontalInset: Self.rowInset)
    }

    @ViewBuilder private var askSection: some View {
        if !ClipListShape.isBlank(model.query), model.askAvailable {
            Section {
                askRow
                    .listRowBackground(
                        answer == nil
                            ? Color.clear : GanchoTokens.Palette.selectionWash)
            }
        }
    }

    @ViewBuilder private var historySections: some View {
        if model.visibleClips.isEmpty {
            Section {
                emptyState
            } header: {
                SectionCountHeader(title: listTitle, count: nil)
                    .homeHeaderInsets()
            }
        } else if model.isGroupedView {
            // Pinned first, then Today / Yesterday / … date sections.
            ForEach(model.sections) { group in
                Section {
                    ForEach(group.clips) { clipRow($0) }
                } header: {
                    SectionCountHeader(
                        title: group.section.title,
                        count: model.headerCount(for: group)
                    )
                    .homeHeaderInsets()
                }
            }
        } else {
            Section {
                ForEach(model.visibleClips) { clipRow($0) }
            } header: {
                SectionCountHeader(title: listTitle, count: model.listCount)
                    .homeHeaderInsets()
            }
        }
        if !model.query.isEmpty, !model.relatedClips.isEmpty {
            Section {
                ForEach(model.relatedClips) { clipRow($0) }
            } header: {
                SectionCountHeader(
                    title: "Related by meaning",
                    count: HeaderCount(value: model.relatedClips.count, isAtLeast: false)
                )
                .homeHeaderInsets()
                .accessibilityIdentifier("meaning-related-heading")
            }
        }

    }

    /// "Ask your clipboard": a one-tap button to answer the typed query from
    /// history, the spinner while it runs, and the grounded answer card. The
    /// section only appears while searching and when the model is available.
    @ViewBuilder private var askRow: some View {
        if isAsking {
            Label("Thinking…", systemImage: "sparkles")
                .font(.callout).foregroundStyle(.secondary)
                .symbolEffect(.pulse, options: .repeating)
        } else if let answer {
            answerCard(answer)
        } else {
            Button {
                runAsk()
            } label: {
                Label("Ask Gancho", systemImage: "sparkles")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(GanchoTokens.Palette.ink2)
            }
            .accessibilityIdentifier("ask-clipboard")
        }
    }

    private func answerCard(_ answer: IOSAppModel.ClipboardAnswer) -> some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
            HStack {
                Label("Answer", systemImage: "sparkles")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(GanchoTokens.Palette.ink2)
                Spacer()
                Button {
                    self.answer = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain).foregroundStyle(.tertiary)
                .accessibilityLabel(Text("Dismiss"))
            }
            Text(answer.answer)
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            if !answer.sources.isEmpty {
                Text("Sources · tap to copy").font(.caption).foregroundStyle(.secondary)
                ForEach(answer.sources.prefix(4)) { clip in
                    Button {
                        Task { await model.copyToPasteboard(clip) }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: clip.kind.symbolName)
                                .font(.caption)
                                .foregroundStyle(GanchoTokens.Palette.kindTint(for: clip.kind))
                            Text(clip.preview).font(.callout).lineLimit(1)
                            Spacer(minLength: 0)
                            Image(systemName: "doc.on.doc")
                                .font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            Label("Answered on this iPhone · nothing sent", systemImage: "lock.shield")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("ask-answer")
    }

    private func runAsk() {
        let question = model.query
        askTask?.cancel()
        answer = nil
        isAsking = true
        askTask = Task { @MainActor in
            let result = await model.askClipboard(question)
            guard !Task.isCancelled, model.query == question else { return }
            isAsking = false
            answer = result
            askTask = nil
        }
    }

    /// One history row: tap opens the peek, swipe and long-press give the
    /// shared row actions, and reaching the last rows pulls the next page.
    private func clipRow(_ item: ClipItem) -> some View {
        Button {
            activeSheet = .peek(item)
        } label: {
            ClipCard(
                item: item, thumbnail: model.thumbnails.cached(for: item),
                currentDeviceName: model.currentDeviceName, showsDomainBadge: true)
        }
        .buttonStyle(.plain)
        .tracksScroll(item.id, in: scrollAnchor)
        .clipDragSource(item, model: model)
        .listRowInsets(Self.rowInsets(vertical: 10))
        .listRowSeparatorTint(GanchoTokens.Palette.hairline)
        .alignmentGuide(.listRowSeparatorTrailing) { $0[.trailing] }
        .task(id: ClipContentVersion(item)) { await model.thumbnails.ensureLoaded(item) }
        .onAppear { Task { await model.loadMoreIfNeeded(item) } }
        .clipRowActions(item, model: model) { activeSheet = .move(item) }
    }

    /// Rows sit straight on the graphite at the screen's 20 pt margin; with
    /// the 40 pt tile a row is 64 pt at the standard text size.
    static let rowInset: CGFloat = 20

    static func rowInsets(vertical: CGFloat) -> EdgeInsets {
        EdgeInsets(top: vertical, leading: rowInset, bottom: vertical, trailing: rowInset)
    }

    private var listTitle: LocalizedStringKey {
        ClipListShape.isBlank(model.query) ? "History" : "Results"
    }

    /// Boards axis (above the type filter), as a horizontal rail of chips: All
    /// clips · Favorites · user boards · New board, each with its count. The
    /// active chip takes the inverse fill; long-press a user board to rename
    /// or delete it.
    private var boardRail: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: GanchoTokens.Spacing.xs) {
                railChip(Text("All clips"), board: nil) { select(board: nil) }
                ForEach(model.boards) { board in
                    railChip(board.displayTitle, board: board) { select(board: board.id) }
                        .contextMenu {
                            if !board.isSystem {
                                Button("Customize board…") {
                                    let current = model.boards.first { $0.id == board.id } ?? board
                                    activeSheet = .boardAppearance(current)
                                }
                                Button("Rename board…") {
                                    renameField = board.name
                                    renameTarget = board
                                }
                                Button("Delete board", role: .destructive) {
                                    boardPendingDeletion = board
                                }
                            }
                        }
                }
                Button {
                    newBoardName = ""
                    showNewBoard = true
                } label: {
                    Label("New board…", systemImage: "plus")
                        .labelStyle(.iconOnly)
                        .font(.subheadline.weight(.medium))
                        .padding(GanchoTokens.Spacing.xs)
                        .ganchoChip(selected: false, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("board-new")
            }
            .padding(.horizontal, GanchoTokens.Spacing.md)
            .padding(.vertical, GanchoTokens.Spacing.xs)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("board-rail")
    }

    /// Every scope's count once they load; the active scope's own until then.
    private func railCount(_ board: Pinboard?) -> Int? {
        if let counts = model.scopeCounts {
            return board.map { counts.boards[$0.id] ?? 0 } ?? counts.total
        }
        return model.selectedBoardID == board?.id ? model.activeScopeCount : nil
    }

    private func railChip(
        _ label: Text, board: Pinboard?, action: @escaping () -> Void
    ) -> some View {
        let isActive = model.selectedBoardID == board?.id
        return Button(action: action) {
            HStack(spacing: 6) {
                if let board { BoardIdentityMark(board: board, size: 10) }
                label.font(.subheadline.weight(.medium)).lineLimit(1)
                if let count = railCount(board) {
                    Text(verbatim: count.formatted())
                        .font(GanchoType.font(.data, size: 12, relativeTo: .caption))
                        .foregroundStyle(
                            isActive
                                ? GanchoTokens.Palette.inverseText.opacity(0.7)
                                : GanchoTokens.Palette.ink3
                        )
                        .accessibilityLabel(Text("\(count) clips"))
                }
            }
            .padding(.horizontal, GanchoTokens.Spacing.sm)
            .padding(.vertical, GanchoTokens.Spacing.xs)
            .ganchoChip(selected: isActive)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private func select(board id: UUID?) {
        model.selectBoard(id)
    }

    private var renamePresented: Binding<Bool> {
        Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })
    }

    private var hasActiveFilter: Bool {
        model.kindFilter != nil || model.kindGroup != .all || model.selectedBoardID != nil
            || model.selectedSourceAppBundleID != nil
    }

    private func clearFilters() {
        model.kindFilter = nil
        model.kindGroup = .all
        model.selectedSourceAppBundleID = nil
        model.selectBoard(nil)
    }

    /// Branches on context so it never lies: a search with no hits, a filter
    /// that excluded everything, or a genuinely empty history (the honest
    /// no-background-capture explanation). Before the split, "Nothing captured
    /// yet" showed up mid-search even when there were clips.
    @ViewBuilder private var emptyState: some View {
        if model.isSearching {
            ProgressView("Searching…")
                .accessibilityIdentifier("search-progress-indicator")
        } else if let failure = model.searchFailure {
            SearchFailureNotice(failure: failure) { Task { await model.search() } }
        } else if !ClipListShape.isBlank(model.query) {
            VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
                Text("No clips match “\(model.query)”.")
                    .foregroundStyle(.secondary)
                if hasActiveFilter {
                    Button("Clear filters") { clearFilters() }
                        .font(.footnote)
                }
            }
        } else if hasActiveFilter {
            VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
                Text("No clips in this filter.")
                    .foregroundStyle(.secondary)
                Button("Clear filters") { clearFilters() }
                    .font(.footnote)
            }
        } else {
            VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
                Text("Nothing captured yet.")
                    .foregroundStyle(.secondary)
                Text(
                    // swiftlint:disable:next line_length
                    "iOS apps can't watch the clipboard in the background — no app can. Capture with the Paste button, the share sheet from any app, or a Shortcut on your Action Button."
                )
                .font(.footnote)
                .foregroundStyle(.tertiary)
            }
        }
    }
}

/// A pushed clip detail that follows the live row, falling back to the
/// deep-linked snapshot when the current list doesn't hold it.
private struct ClipDetailDestination: View {
    @Environment(IOSAppModel.self) private var model
    /// Kept as first passed, so the clip stays drawn while it is popped.
    @State var session: OpenClipSession
    @Binding var activeSheet: CaptureSheet?

    var body: some View {
        if let item = model.captures.first(where: { $0.id == session.clipID })
            ?? session.linkedClip
        {
            ClipDetailView(item: item, session: session, hostSheet: $activeSheet)
        } else {
            ContentUnavailableView("This clip is no longer available", systemImage: "tray")
        }
    }
}

/// `UIPasteControl` wrapper: the system button that pastes WITHOUT any
/// banner or alert, because the OS itself mediates the user's tap.
struct PasteControlView: UIViewRepresentable {
    var cornerStyle: UIButton.Configuration.CornerStyle = .capsule
    /// The second, neutral control on the status card; the accent stays on one.
    var quiet = false
    let onPaste: ([NSItemProvider]) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPaste: onPaste)
    }

    func makeUIView(context: Context) -> UIPasteControl {
        // The primary verb, drawn by the system: it grants one-time access on
        // tap, with no "pasted from" banner.
        let config = UIPasteControl.Configuration()
        config.cornerStyle = cornerStyle
        config.displayMode = quiet ? .labelOnly : .iconAndLabel
        // Opaque fills: the system only honours a control it can read.
        config.baseBackgroundColor =
            quiet ? .tertiarySystemBackground : GanchoTokens.PrimaryVerb.uiFill
        config.baseForegroundColor = quiet ? .label : GanchoTokens.PrimaryVerb.uiInk
        let control = UIPasteControl(configuration: config)
        control.target = context.coordinator.target
        // The identifier and label assistive tech sees come from the SwiftUI
        // modifiers at the call site: SwiftUI writes its accessibility attributes
        // onto the hosted view (the UIKit-side label alone left VoiceOver reading
        // the system's "Paste"), which is also why an identifier on an enclosing
        // container would mask this control. The UIKit-side copies only keep the
        // control queryable if those modifiers are ever dropped.
        control.isAccessibilityElement = true
        control.accessibilityIdentifier = quiet ? "pasteboard-card-paste" : "paste-control"
        control.accessibilityLabel = String(localized: "Paste into Gancho")
        control.accessibilityTraits.insert(.button)
        return control
    }

    func updateUIView(_ control: UIPasteControl, context: Context) {}

    @MainActor
    final class Coordinator {
        let target: PasteTarget

        init(onPaste: @escaping ([NSItemProvider]) -> Void) {
            target = PasteTarget(onPaste: onPaste)
        }
    }

    /// Hidden responder the control targets; accepts text, URLs, images.
    @MainActor
    final class PasteTarget: UIResponder {
        private let onPaste: ([NSItemProvider]) -> Void

        init(onPaste: @escaping ([NSItemProvider]) -> Void) {
            self.onPaste = onPaste
            super.init()
            pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: [
                UTType.plainText.identifier,
                UTType.url.identifier,
                UTType.image.identifier
            ])
        }

        override func paste(itemProviders: [NSItemProvider]) {
            onPaste(itemProviders)
        }
    }
}

/// A list section's title with the count the list can vouch for ("Today 5",
/// "Results 50+"); no number while more rows may still load into it.
extension ClipSection {
    /// The header both history layouts show over this section.
    var title: LocalizedStringKey {
        switch self {
        case .pinned: "Pinned"
        case .date(let bucket):
            switch bucket {
            case .today: "Today"
            case .yesterday: "Yesterday"
            case .thisMonth: "This month"
            case .lastMonth: "Last month"
            case .thisYear: "This year"
            case .lastYear: "Last year"
            case .older: "Older"
            }
        }
    }
}

extension View {
    /// A Home section header at the rows' 20 pt margin.
    fileprivate func homeHeaderInsets() -> some View {
        listRowInsets(CaptureView.rowInsets(vertical: GanchoTokens.Spacing.xxs))
    }
}

struct SectionCountHeader: View {
    let title: LocalizedStringKey
    let count: HeaderCount?

    var body: some View {
        HStack {
            Text(title).textCase(.uppercase).tracking(0.8)
            Spacer(minLength: GanchoTokens.Spacing.xs)
            if let count {
                Text(verbatim: count.value.formatted() + (count.isAtLeast ? "+" : ""))
            }
        }
        .font(GanchoType.font(.data, size: 11, weight: .medium, relativeTo: .caption2))
        .foregroundStyle(GanchoTokens.Palette.ink3)
        // Spoken in the title's own case, not the caps it is drawn in.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenLabel)
        .accessibilityAddTraits(.isHeader)
    }

    private var spokenLabel: Text {
        guard let count else { return Text(title) }
        let clips =
            count.isAtLeast
            ? Text("At least \(count.value) clips") : Text("\(count.value) clips")
        return Text("\(Text(title)), \(clips)")
    }
}
