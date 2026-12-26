import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

/// The one context menu for a clip, wherever it is listed, so two surfaces
/// cannot drift apart. The order is fixed: what the surface opens, pastes or
/// copies; organizing; secrecy; Delete. A surface leaves out what it lacks, and
/// `primary` is never empty where nothing else sits above the first divider.
struct ClipContextMenu<Primary: View>: View {
    let clip: ClipItem
    let model: AppModel
    let boards: [Pinboard]
    let deleteIdentifier: String
    let copyImageText: () -> Void
    var paste: ((PasteTransform) -> Void)?
    var newBoard: (() -> Void)?
    var removeFromBoard: (() -> Void)?
    var offersStack = false
    var offersSecrecy = false
    @ViewBuilder var primary: Primary

    var body: some View {
        Group { items }.contextMenuIcons()
    }

    @ViewBuilder private var items: some View {
        primary
        if let paste {
            Menu("Paste as", systemImage: "doc.on.clipboard") {
                ForEach(PasteTransform.allCases, id: \.self) { transform in
                    Button(LocalizedStringKey(transform.title)) { paste(transform) }
                }
            }
        }
        if model.canCopyImageText(clip) {
            Button("Copy text from image", systemImage: "text.viewfinder", action: copyImageText)
                .accessibilityIdentifier("image-copy-text")
        }
        Divider()
        Button(clip.isPinned ? "Unpin" : "Pin", systemImage: clip.isPinned ? "pin.slash" : "pin") {
            model.togglePin(clip)
        }
        Menu("Add to board", systemImage: "tray") {
            ForEach(boards) { board in
                Button {
                    model.assign(clip, toBoard: board)
                } label: {
                    board.displayTitle
                }
            }
            if newBoard != nil || removeFromBoard != nil { Divider() }
            if let newBoard {
                Button("New board…", systemImage: "plus", action: newBoard)
            }
            if let removeFromBoard {
                Button("Remove from board", systemImage: "minus.circle", action: removeFromBoard)
            }
        }
        Button("Save as snippet", systemImage: "text.badge.plus") {
            model.promoteToSnippet(clip)
        }
        if offersStack {
            Button("Add to paste stack", systemImage: "square.stack.3d.up") {
                model.pushToStack(clip)
            }
        }
        if let secrecy {
            Divider()
            switch secrecy {
            case .unmark:
                Button("Not a secret", systemImage: "lock.open") {
                    model.clipPendingNotSecret = clip
                }
            case .mark:
                Button("Mark as secret", systemImage: "lock") { model.markSecret(clip) }
            }
        }
        Divider()
        Button("Delete", systemImage: "trash", role: .destructive) { model.delete(clip) }
            .accessibilityIdentifier(deleteIdentifier)
    }

    private enum Secrecy { case mark, unmark }

    private var secrecy: Secrecy? {
        guard offersSecrecy else { return nil }
        if clip.isSensitive, clip.kind != .image, model.secretRevealAllowed { return .unmark }
        return model.canMarkSecret(clip) ? .mark : nil
    }
}

/// The context menu of a board the user made, in the panel's rail and the
/// Library's sidebar. A system board has none.
struct BoardContextMenu: View {
    let board: Pinboard
    let customize: () -> Void
    let rename: () -> Void
    let delete: () -> Void

    var body: some View {
        if !board.isSystem {
            Group {
                Button("Customize board…", systemImage: "paintpalette", action: customize)
                Button("Rename board…", systemImage: "pencil", action: rename)
                Divider()
                Button("Delete board", systemImage: "trash", role: .destructive, action: delete)
            }
            .contextMenuIcons()
        }
    }
}

extension View {
    /// A Mac menu drops a label's symbol unless the style asks for it.
    func contextMenuIcons() -> some View { labelStyle(.titleAndIcon) }
}
