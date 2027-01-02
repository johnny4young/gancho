import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

/// The layout for a regular size: boards, types and apps in the sidebar with the
/// pasteboard docked under them, history in the content column, the clip's
/// detail on the right. The same model and shell the compact stack drives.
struct IPadSplitView: View {
    @Environment(IOSAppModel.self) private var model
    @Binding var selectedID: UUID?
    let session: OpenClipSession?
    @Binding var activeSheet: CaptureSheet?
    var searchFocused: FocusState<Bool>.Binding
    let scrollAnchor: HistoryScrollAnchor
    @State private var sidebarVisible = false
    @State private var pickCount = 0
    private let keyboard = HardwareKeyboard.shared

    var body: some View {
        @Bindable var model = model
        HistorySplitView(openClipID: openClip?.id, pickCount: pickCount) {
            IPadSidebar(isVisible: $sidebarVisible)
        } content: {
            List(selection: picks) {
                if model.storageIsEphemeral { StorageWarningSection() }
                SyncStatusSection()
                // The docked card's status moves here with its Paste control.
                if !sidebarVisible { PasteboardSection() }
                // The sidebar has no row for a single kind picked in the stack.
                if model.kindFilter != nil {
                    HistoryFilterChipsRow(onlyKind: true)
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                }
                historyRows
            }
            .overlay {
                // Gate on the storage warning so the empty-state doesn't cover
                // the "History isn't being saved" row when the store is ephemeral.
                if model.visibleClips.isEmpty && !model.storageIsEphemeral {
                    if model.isSearching {
                        ProgressView("Searching…")
                            .accessibilityIdentifier("search-progress-indicator")
                    } else if let failure = model.searchFailure {
                        SearchFailureNotice(failure: failure) { Task { await model.search() } }
                    } else {
                        ContentUnavailableView(
                            "No clips here", systemImage: "tray",
                            description: Text("Copy or share something to Gancho to see it here."))
                    }
                }
            }
            .restoresScroll(from: scrollAnchor, clips: model.visibleClips)
            .safeAreaInset(edge: .bottom) {
                if keyboard.isConnected { KeyboardLegend() }
            }
            .reuseSuggestionInset()
            .deletionUndoInset()
            .searchable(
                text: $model.query, placement: .toolbar, prompt: Text("Search your clipboard")
            )
            .searchFocused(searchFocused)
            .onChange(of: model.query) { _, _ in filterChanged() }
            .navigationTitle(Text("History"))
            .navigationSubtitle(historySubtitle)
            .toolbar {
                CaptureToolbar(
                    layout: .split, model: model, activeSheet: $activeSheet,
                    splitShowsPaste: !sidebarVisible)
            }
            .refreshable { await model.forceSync() }
        } detail: {
            if let session, let item = openClip {
                // The id gives every clip fresh detail state: a revealed secret
                // or a draft must never carry over to the next selection.
                ClipDetailView(
                    item: item, session: session, hostSheet: $activeSheet,
                    showsCopyShortcut: keyboard.isConnected, allowsDragOut: true
                )
                .id(item.id)
            } else {
                Text("Select a clip")
                    .foregroundStyle(.secondary)
            }
        }
        .onChange(of: model.kindGroup) { _, _ in filterChanged() }
        .onChange(of: model.kindFilter) { _, _ in filterChanged() }
        .onChange(of: model.selectedBoardID) { _, _ in filterChanged() }
        .onChange(of: model.selectedSourceAppBundleID) { _, _ in filterChanged() }
    }

    private var openClip: ClipItem? { session?.resolve(in: model.visibleClips) }

    private var picks: Binding<UUID?> {
        Binding(
            get: { selectedID },
            set: {
                selectedID = $0
                pickCount += 1
            })
    }

    /// A search or a filter drops a clip it leaves out, so the detail is not a
    /// ghost of it. A plain reload does not: the clip may be past the loaded page.
    private func filterChanged() {
        Task {
            await model.search()
            if !model.visibleClips.contains(where: { $0.id == selectedID }) { selectedID = nil }
        }
    }

    /// Pinned first, then the date sections, each with what it can vouch for;
    /// a board or a search lists flat.
    @ViewBuilder private var historyRows: some View {
        if model.isGroupedView {
            ForEach(model.sections) { group in
                Section {
                    ForEach(group.clips) { clipRow($0) }
                } header: {
                    SectionCountHeader(
                        title: group.section.title, count: model.headerCount(for: group))
                }
            }
        } else if !model.visibleClips.isEmpty {
            Section {
                ForEach(model.visibleClips) { clipRow($0) }
            } header: {
                SectionCountHeader(
                    title: ClipListShape.isBlank(model.query) ? "History" : "Results",
                    count: model.listCount)
            }
        }
    }

    /// The scope's total while nothing narrows it; otherwise what the list
    /// itself can vouch for.
    private var historySubtitle: Text {
        let narrowed =
            !ClipListShape.isBlank(model.query) || model.kindFilter != nil
            || model.kindGroup != .all
            || model.selectedSourceAppBundleID != nil
        if !narrowed, let total = model.activeScopeCount { return Text("\(total) clips") }
        guard narrowed, let count = model.listCount else { return Text(verbatim: "") }
        return count.isAtLeast
            ? Text("At least \(count.value) clips") : Text("\(count.value) clips")
    }

    private func clipRow(_ item: ClipItem) -> some View {
        ClipCard(
            item: item, thumbnail: model.thumbnails.cached(for: item),
            currentDeviceName: model.currentDeviceName, showsDomainBadge: true
        )
        .tag(item.id)
        .tracksScroll(item.id, in: scrollAnchor)
        .clipDragSource(item, model: model)
        .task(id: ClipContentVersion(item)) { await model.thumbnails.ensureLoaded(item) }
        .onAppear { Task { await model.loadMoreIfNeeded(item) } }
        .clipRowActions(item, model: model) { activeSheet = .move(item) }
    }
}
