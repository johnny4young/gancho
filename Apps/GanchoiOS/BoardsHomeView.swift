import ClipboardCore
import GanchoAI
import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WidgetKit

/// A board's identity color as a small filled dot — the quiet per-board accent
/// the design asks for (Favorites wears the warm favorite hue). Shared by every board row.
struct BoardDot: View {
    let board: Pinboard
    var size: CGFloat = 12

    var body: some View {
        BoardIdentityMark(board: board, size: size)
    }
}

/// The move-to-board primitive: a quick "file this clip" sheet reached by
/// swiping a row. A clip can live in several boards at once, so this is a
/// multi-select — each tap toggles membership and saves immediately (the
/// change rides the clip's sync record). A board can be created inline, which
/// files the clip into it in one step.
struct MoveToBoardSheet: View {
    @Environment(IOSAppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let item: ClipItem
    @State private var memberIDs: Set<UUID> = []
    @State private var newBoardName = ""
    @FocusState private var newFieldFocused: Bool

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(model.boards) { board in
                        Button {
                            toggle(board)
                        } label: {
                            HStack(spacing: GanchoTokens.Spacing.sm) {
                                BoardDot(board: board)
                                board.displayTitle
                                Spacer()
                                if memberIDs.contains(board.id) {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(GanchoTokens.Palette.ink2)
                                        .fontWeight(.semibold)
                                }
                            }
                        }
                        .tint(.primary)
                        .accessibilityIdentifier("move-board-\(board.id.uuidString)")
                    }
                }
                Section {
                    HStack {
                        Image(systemName: "plus").foregroundStyle(.secondary)
                        TextField("New board", text: $newBoardName)
                            .focused($newFieldFocused)
                            .submitLabel(.done)
                            .onSubmit(createAndFile)
                        if BoardsController.boardName(newBoardName) != nil {
                            Button("Add", action: createAndFile).ganchoTextButton()
                        }
                    }
                }
            }
            .navigationTitle("Add to board")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .task {
            await model.refreshBoards()
            memberIDs = await model.boardMembership(for: item)
        }
    }

    private func toggle(_ board: Pinboard) {
        let isMember = memberIDs.contains(board.id)
        Task {
            guard await model.setBoardMembership(item, board: board, member: !isMember) else {
                return
            }
            memberIDs = await model.boardMembership(for: item)
            UISelectionFeedbackGenerator().selectionChanged()
        }
    }

    private func createAndFile() {
        guard let name = BoardsController.boardName(newBoardName) else { return }
        newBoardName = ""
        newFieldFocused = false
        Task {
            if await model.createBoard(named: name, filing: item) != nil {
                memberIDs = await model.boardMembership(for: item)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        }
    }
}

/// The boards home — the managed list the rail's quick switcher can't be.
/// Smart boards (All clips, Favorites) sit above the user's boards, each with
/// its identity color and live clip count. Tapping a board scopes the history
/// to it; a board can be created, customized, renamed, or deleted here.
/// Reordering and per-board sharing remain deliberately deferred.
struct BoardsHomeView: View {
    @Environment(IOSAppModel.self) var model
    @Environment(\.dismiss) private var dismiss
    var onDeleteClip: ((UUID) -> Void)?
    @State private var totalCount = 0
    @State private var counts: [UUID: Int] = [:]
    @State private var showNewBoard = false
    @State private var newBoardName = ""
    @State private var renameTarget: Pinboard?
    @State private var renameField = ""
    @State private var appearanceTarget: Pinboard?
    @State private var boardPendingDeletion: Pinboard?
    @State var awaitingSync: Set<UUID> = []
    @State var snippets: [ClipItem] = []

    private var systemBoards: [Pinboard] { model.boards.filter(\.isSystem) }
    private var userBoards: [Pinboard] { model.boards.filter { !$0.isSystem } }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        open(nil)
                    } label: {
                        boardLabel(
                            Text("All clips"), icon: Image(systemName: "tray.full"),
                            tint: .secondary, count: totalCount)
                    }
                    .tint(.primary)
                    ForEach(systemBoards) { boardRow($0) }
                }
                Section {
                    ForEach(userBoards) { boardRow($0) }
                    Button {
                        newBoardName = ""
                        showNewBoard = true
                    } label: {
                        Label("New board", systemImage: "plus")
                    }
                    .accessibilityIdentifier("boards-home-new")
                } header: {
                    boardsHeader
                } footer: {
                    boardsFooter
                }
                if !snippets.isEmpty { snippetsSection }
            }
            .navigationTitle("Boards")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .alert("New board", isPresented: $showNewBoard) {
                TextField("Board name", text: $newBoardName)
                Button("Cancel", role: .cancel) {}
                Button("Create") {
                    model.createBoard(named: newBoardName)
                    Task { await reload() }
                }
                .disabled(BoardsController.boardName(newBoardName) == nil)
            }
            .alert("Rename board", isPresented: renamePresented) {
                TextField("Board name", text: $renameField)
                Button("Cancel", role: .cancel) {}
                Button("Rename") {
                    if let renameTarget { model.renameBoard(renameTarget, name: renameField) }
                }
                .disabled(BoardsController.boardName(renameField) == nil)
            }
            .sheet(item: $appearanceTarget) { board in
                BoardIdentityEditor(board: board) { colorHex, emoji in
                    await model.updateBoardIdentity(
                        board, colorHex: colorHex, emoji: emoji)
                }
            }
            .confirmationDialog(
                "Delete this board?",
                isPresented: Binding(
                    get: { boardPendingDeletion != nil },
                    set: { if !$0 { boardPendingDeletion = nil } }),
                presenting: boardPendingDeletion
            ) { board in
                Button("Delete board", role: .destructive) { delete(board) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Your clips stay in history — only the board is removed.")
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .task { await reload() }
        // A sync pass while the sheet is open changes what each board says.
        .onChange(of: model.syncStatus) { _, _ in
            Task { awaitingSync = await model.boardsAwaitingSync() }
        }
    }

    private var renamePresented: Binding<Bool> {
        Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })
    }

    @ViewBuilder
    private func boardRow(_ board: Pinboard) -> some View {
        Button {
            open(board.id)
        } label: {
            boardLabel(
                board.displayTitle,
                icon: BoardDot(board: board, size: 14), tint: .primary,
                count: counts[board.id] ?? 0,
                subtitle: board.isSystem ? nil : syncSubtitle(board))
        }
        .tint(.primary)
        .accessibilityIdentifier("boards-home-\(board.id.uuidString)")
        .contextMenu {
            if !board.isSystem { boardActions(board) }
        }
        .swipeActions(edge: .trailing) {
            if !board.isSystem {
                Button(role: .destructive) {
                    boardPendingDeletion = board
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                Button {
                    renameField = board.name
                    renameTarget = board
                } label: {
                    Label("Rename", systemImage: "pencil")
                }
                .tint(GanchoTokens.Palette.controlTint)
                Button {
                    appearanceTarget = currentBoard(board)
                } label: {
                    Label("Appearance", systemImage: "paintpalette")
                }
                .tint(GanchoTokens.Palette.controlTint)
            }
        }
    }

    @ViewBuilder
    private func boardActions(_ board: Pinboard) -> some View {
        Button {
            appearanceTarget = currentBoard(board)
        } label: {
            Label("Customize board", systemImage: "paintpalette")
        }
        Button {
            renameField = board.name
            renameTarget = board
        } label: {
            Label("Rename board", systemImage: "pencil")
        }
        Button(role: .destructive) {
            boardPendingDeletion = board
        } label: {
            Label("Delete board", systemImage: "trash")
        }
    }

    private func currentBoard(_ board: Pinboard) -> Pinboard {
        model.boards.first { $0.id == board.id } ?? board
    }

    private func boardLabel(
        _ title: Text, icon: some View, tint: Color, count: Int, subtitle: Text? = nil
    ) -> some View {
        HStack(spacing: GanchoTokens.Spacing.sm) {
            icon.frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                title.foregroundStyle(tint)
                if let subtitle { subtitle.font(.footnote).foregroundStyle(.secondary) }
            }
            Spacer(minLength: GanchoTokens.Spacing.sm)
            Text("\(count)").foregroundStyle(.secondary).monospacedDigit()
        }
    }

    private func open(_ id: UUID?) {
        model.selectBoard(id)
        dismiss()
    }

    private func delete(_ board: Pinboard) {
        model.deleteBoard(board)
        Task { await reload() }
    }

    private func reload() async {
        await model.refreshBoards()
        awaitingSync = await model.boardsAwaitingSync()
        snippets = await model.snippetList()
        totalCount = await model.clipCount()
        var fresh: [UUID: Int] = [:]
        for board in model.boards { fresh[board.id] = await model.clipCount(in: board) }
        counts = fresh
    }
}
