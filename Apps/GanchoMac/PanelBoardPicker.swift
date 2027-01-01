import AppKit
import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

/// The ⌘B board picker: file the selected clip or selection into (or out of) boards without
/// the mouse. Type to filter; ↑↓ move; Return toggles the highlighted board;
/// ⌘Return (or the "New board" row) creates a board and files the clip; Esc
/// closes. Membership changes go through `AppModel.setBoardMembership`, which
/// marks the clip needs-upload, so the board set syncs.
struct PanelBoardPicker: View {
    @Environment(AppModel.self) private var model
    let items: [ClipItem]
    let onClose: () -> Void

    @State private var filter = ""
    @State private var memberIDs: Set<UUID> = []
    @State private var selection = 0
    @State private var pointer = PointerRest(at: .zero)
    @State private var isCreating = false
    @State private var membershipLoaded = false
    @State private var pendingBoardIDs: Set<UUID> = []
    @State private var membershipRequest = UUID()
    @FocusState private var fieldFocused: Bool

    private var matches: [Pinboard] { BoardPickerFilter.matches(model.boards, query: filter) }
    private var canCreate: Bool { BoardPickerFilter.canCreate(model.boards, query: filter) }
    private var trimmedFilter: String {
        filter.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    /// Total selectable rows: the filtered boards plus the optional create row.
    private var rowCount: Int { matches.count + (canCreate ? 1 : 0) }

    init(items: [ClipItem], onClose: @escaping () -> Void) {
        self.items = items
        self.onClose = onClose
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.18)
                .contentShape(Rectangle())
                .onTapGesture { onClose() }
            card
        }
        .transition(.opacity)
        .task(id: items.map(\.id)) { await refreshMembership(resetting: true) }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
            HStack {
                Text("Add to board").panelFont(.headline)
                Spacer(minLength: 0)
                IconActionButton(
                    "Close", systemImage: "xmark.circle.fill",
                    identifier: "board-picker-close-button", action: onClose
                )
                .foregroundStyle(.secondary)
            }
            TextField("Filter or new board name", text: $filter)
                .accessibilityIdentifier("board-picker-filter")
                .textFieldStyle(.roundedBorder)
                .focused($fieldFocused)
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.upArrow) { move(-1) }
                .onKeyPress(.escape) {
                    // Remove the overlay on the next actor turn. Removing it
                    // synchronously lets the same Escape continue into the
                    // newly exposed panel handler, which closes the panel too.
                    Task { @MainActor in
                        await Task.yield()
                        onClose()
                    }
                    return .handled
                }
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers.contains(.command) {
                        createIfPossible()
                    } else {
                        commitSelection()
                    }
                    return .handled
                }
                .onChange(of: filter, initial: true) { _, _ in
                    pointer = PointerRest(at: NSEvent.mouseLocation)
                    selection = 0
                }
                .onChange(of: rowCount) { _, count in
                    selection = count == 0 ? 0 : min(selection, count - 1)
                }

            ScrollView {
                VStack(spacing: 2) {
                    ForEach(Array(matches.enumerated()), id: \.element.id) { index, board in
                        boardRow(board, index: index)
                    }
                    if canCreate {
                        createRow(index: matches.count)
                    }
                    if rowCount == 0 {
                        Text("No boards yet — type a name to create one.")
                            .panelFont(.caption)
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 4)
                    }
                }
            }
            .frame(maxHeight: 240)

            Text("↑↓ move · ↩ toggle · ⌘↩ new board · esc close")
                .panelFont(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(GanchoTokens.Spacing.md)
        .frame(width: 320)
        .ganchoSurface(radius: GanchoTokens.Radius.lg)
        .task {
            await Task.yield()
            guard !Task.isCancelled else { return }
            fieldFocused = true
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityIdentifier("board-picker")
    }

    private func boardRow(_ board: Pinboard, index: Int) -> some View {
        let isMember = memberIDs.contains(board.id)
        return Button {
            toggle(board)
        } label: {
            HStack(spacing: GanchoTokens.Spacing.xs) {
                Image(systemName: isMember ? "checkmark.circle.fill" : board.sfSymbol)
                    .foregroundStyle(
                        isMember
                            ? AnyShapeStyle(GanchoTokens.Palette.ink)
                            : AnyShapeStyle(.secondary))
                board.displayTitle
                Spacer(minLength: 0)
            }
            .panelFont(.callout)
            .padding(.horizontal, GanchoTokens.Spacing.xs)
            .padding(.vertical, 5)
            .background(
                index == selection
                    ? AnyShapeStyle(GanchoTokens.Palette.selectionWash)
                    : AnyShapeStyle(.clear),
                in: RoundedRectangle(cornerRadius: GanchoTokens.Radius.sm, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(!membershipLoaded || pendingBoardIDs.contains(board.id))
        .pointerHighlights($pointer) { selection = index }
        .accessibilityValue(isMember ? Text("Selected") : Text("Not selected"))
        .accessibilityIdentifier("board-picker-board-row")
    }

    private func createRow(index: Int) -> some View {
        Button {
            createIfPossible()
        } label: {
            HStack(spacing: GanchoTokens.Spacing.xs) {
                Image(systemName: "plus.circle.fill").foregroundStyle(
                    GanchoTokens.Palette.ink2)
                Text(isCreating ? "Creating board…" : "New board")
                Text(verbatim: "“\(trimmedFilter)”").foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .panelFont(.callout)
            .padding(.horizontal, GanchoTokens.Spacing.xs)
            .padding(.vertical, 5)
            .background(
                index == selection
                    ? AnyShapeStyle(GanchoTokens.Palette.selectionWash)
                    : AnyShapeStyle(.clear),
                in: RoundedRectangle(cornerRadius: GanchoTokens.Radius.sm, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(isCreating)
        .pointerHighlights($pointer) { selection = index }
        .accessibilityIdentifier("board-picker-create-row")
    }

    // MARK: - Actions

    private func move(_ delta: Int) -> KeyPress.Result {
        guard rowCount > 0 else { return .handled }
        pointer = PointerRest(at: NSEvent.mouseLocation)
        selection = max(0, min(rowCount - 1, selection + delta))
        return .handled
    }

    /// Return: toggle the highlighted board, or create if the highlight is the
    /// create row.
    private func commitSelection() {
        guard rowCount > 0 else { return }
        if selection < matches.count {
            toggle(matches[selection])
        } else if canCreate {
            createIfPossible()
        }
    }

    private func toggle(_ board: Pinboard) {
        guard membershipLoaded, pendingBoardIDs.insert(board.id).inserted else { return }
        let member = memberIDs.contains(board.id)
        Task {
            defer { pendingBoardIDs.remove(board.id) }
            await model.setBoardMembership(items, board: board, member: !member)
            await refreshMembership()
        }
    }

    /// Only a new target locks every row; a refresh after a toggle keeps the
    /// other rows usable, so fast ↩ presses on different boards all apply.
    private func refreshMembership(resetting: Bool = false) async {
        let request = UUID()
        membershipRequest = request
        if resetting { membershipLoaded = false }
        let ids = await model.commonBoardMembership(for: items)
        guard !Task.isCancelled, membershipRequest == request else { return }
        memberIDs = ids
        membershipLoaded = true
    }

    private func createIfPossible() {
        guard canCreate, !isCreating else { return }
        let name = trimmedFilter
        isCreating = true
        Task { @MainActor in
            defer { isCreating = false }
            if items.count == 1, let item = items.first {
                let outcome = await model.createBoard(named: name, assigning: item)
                if case .created(_, filedClip: true) = outcome { onClose() }
                return
            }
            let outcome = await model.createBoard(named: name)
            guard case .created(let boardID, filedClip: false) = outcome,
                let board = model.boards.first(where: { $0.id == boardID })
            else { return }
            if await model.setBoardMembership(items, board: board, member: true) {
                onClose()
            }
        }
    }
}
