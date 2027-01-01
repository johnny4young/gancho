import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

/// The panel's modal layer: creating or renaming a board, confirming a board
/// deletion, and every panel sheet (snippet fill, board appearance, combined
/// text, AI context and saved filters).
///
/// `PanelView` stays the single navigation owner — it still holds the state
/// these bind to and the focus and keyboard semantics around them. This
/// modifier owns only the presentation wiring, and reaches the app model
/// through closures so the modal layer cannot grow its own data dependencies.
struct PanelSheetPresentations: ViewModifier {
    /// The panel has one native sheet presentation slot. Keeping snippet
    /// filling and board appearance in one enum avoids the unreliable
    /// multiple-sheet state that previously made presentations silently
    /// compete.
    ///
    /// Nested because Swift cannot scope a type to the two files that share
    /// it: this is an implementation detail of the modal layer, and only the
    /// owner holding its state should name it.
    enum Sheet: Identifiable {
        case snippet(SnippetFillRequest)
        case boardAppearance(Pinboard)
        case combinedText(CombinedTextSelection)
        case aiContext(CombinedTextSelection)
        case savedFilter(SmartCollectionRule)
        case notSecret(AppModel.PendingNotSecret)
        case importHistory

        var id: String {
            switch self {
            case .snippet(let request): "snippet-\(request.id.uuidString)"
            case .boardAppearance(let board): "board-appearance-\(board.id.uuidString)"
            case .combinedText(let selection): "combined-\(selection.id.uuidString)"
            case .aiContext(let selection): "ai-context-\(selection.id.uuidString)"
            case .savedFilter(let rule): "saved-filter-\(rule.id.uuidString)"
            case .notSecret(let pending): "not-secret-\(pending.id.uuidString)"
            case .importHistory: "import-history"
            }
        }
    }

    let boardSheetTitle: LocalizedStringKey
    let boardSheetConfirm: LocalizedStringKey
    @Binding var boardSheetPresented: Bool
    @Binding var boardNameField: String
    @Binding var boardPendingDeletion: Pinboard?
    @Binding var presentedSheet: Sheet?
    /// Runs once a sheet is gone, when the next one or a dialog can present.
    let sheetDismissed: () -> Void
    let commitBoardSheet: () -> Void
    /// Also clears a board filter still pointing at the deleted board, which is
    /// why the caller supplies this rather than the modifier calling the model.
    let deleteBoard: (Pinboard) -> Void
    let pasteSnippet: (SnippetFillRequest, [String: String], [Int: Date]) -> Void
    let updateBoardIdentity: @MainActor (Pinboard, String?, String?) async -> Bool
    /// The review and filter sheets need the app model; the owner builds them.
    let reviewSheet: (Sheet) -> AnyView

    func body(content: Content) -> some View {
        content
            .alert(boardSheetTitle, isPresented: $boardSheetPresented) {
                TextField("Board name", text: $boardNameField)
                Button("Cancel", role: .cancel) {}
                Button(boardSheetConfirm) { commitBoardSheet() }
                    .disabled(BoardsController.boardName(boardNameField) == nil)
            }
            .confirmationDialog(
                "Delete this board?",
                isPresented: Binding(
                    get: { boardPendingDeletion != nil },
                    set: { if !$0 { boardPendingDeletion = nil } }),
                presenting: boardPendingDeletion
            ) { board in
                Button("Delete board", role: .destructive) { deleteBoard(board) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Your clips stay in history — only the board is removed.")
            }
            .sheet(item: $presentedSheet, onDismiss: sheetDismissed) { sheet in
                switch sheet {
                case .snippet(let request):
                    SnippetFillSheet(request: request) { values, dates in
                        pasteSnippet(request, values, dates)
                        presentedSheet = nil
                    } onCancel: {
                        presentedSheet = nil
                    }
                case .boardAppearance(let board):
                    BoardIdentityEditor(board: board) { colorHex, emoji in
                        await updateBoardIdentity(board, colorHex, emoji)
                    }
                case .combinedText, .aiContext, .savedFilter, .notSecret, .importHistory:
                    reviewSheet(sheet)
                }
            }
    }
}
