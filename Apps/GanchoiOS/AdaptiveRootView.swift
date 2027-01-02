import GanchoAppCore
import GanchoKit
import SwiftUI

/// The root on every device: the split view where both size classes are regular
/// (iPad, an open iPhone Duo), the stack elsewhere, a large iPhone in landscape
/// included. Each shell goes away when the size changes, so what the user is
/// doing lives here: the open clip, the sheet and the list's place.
struct AdaptiveRootView: View {
    @Environment(IOSAppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var session: OpenClipSession?
    @State private var activeSheet: CaptureSheet?
    @State private var scrollAnchor = HistoryScrollAnchor()
    /// Bound to the history search field so ⌘F can focus it from a hardware
    /// keyboard (Magic Keyboard / Smart Keyboard Folio).
    @FocusState private var searchFocused: Bool

    /// Read from the window, which the keyboard and sheets do not resize.
    private var isSplit: Bool {
        horizontalSizeClass == .regular && verticalSizeClass == .regular
    }

    private var openClipID: Binding<UUID?> {
        Binding(get: { session?.clipID }, set: { open($0) })
    }

    var body: some View {
        Group {
            if isSplit {
                IPadSplitView(
                    selectedID: openClipID, session: session, activeSheet: $activeSheet,
                    searchFocused: $searchFocused, scrollAnchor: scrollAnchor)
            } else {
                CaptureView(
                    openClipID: openClipID, session: session, activeSheet: $activeSheet,
                    searchFocused: $searchFocused, scrollAnchor: scrollAnchor)
            }
        }
        .fullScreenCover(
            item: Binding(get: { session?.fullImage }, set: { session?.fullImage = $0 })
        ) { item in
            FullScreenImageView(item: item).environment(model)
        }
        // Hardware-keyboard shortcuts: ⌘F focus search, ⌘⏎ copy the open clip,
        // ⌘1–9 copy the Nth recent clip. ↑↓ row navigation comes free from the
        // split view's list selection.
        .background { keyboardCommands }
        .captureShell(activeSheet: $activeSheet) { clip in
            // The split view peeks at a clip its filters don't show.
            if isSplit, !model.visibleClips.contains(where: { $0.id == clip.id }) {
                activeSheet = .peek(clip)
            } else {
                activeSheet = nil
                open(clip.id, linked: clip)
            }
        }
        .onChange(of: model.undoableDeletion) { _, deletion in
            if let id = session?.clipID, deletion?.clipIDs.contains(id) == true { open(nil) }
        }
        .onChange(of: model.reloadCount) { _, _ in
            guard let session else { return }
            Task {
                let exists = await session.refresh(from: model.store)
                if !exists, self.session === session { open(nil) }
            }
        }
    }

    private func open(_ id: UUID?, linked: ClipItem? = nil) {
        guard id != session?.clipID else { return }
        session?.isHeld = false
        session = id.map { id in
            OpenClipSession(
                clipID: id, item: linked ?? model.visibleClips.first { $0.id == id }, isHeld: true)
        }
    }

    /// Invisible buttons whose only job is to carry `.keyboardShortcut`s for a
    /// connected hardware keyboard. Kept off-screen (`background` + zero opacity)
    /// so they never affect layout or VoiceOver.
    @ViewBuilder private var keyboardCommands: some View {
        Group {
            Button(action: { searchFocused = true }, label: { Color.clear })
                .keyboardShortcut("f", modifiers: .command)
            Button(action: copyOpenClip, label: { Color.clear })
                .keyboardShortcut(.return, modifiers: .command)
            ForEach(1...9, id: \.self) { n in
                Button(action: { copyClip(at: n - 1) }, label: { Color.clear })
                    .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: .command)
            }
        }
        .opacity(0)
        .accessibilityHidden(true)
    }

    private func copyOpenClip() {
        guard let item = session?.resolve(in: model.visibleClips) else { return }
        Task { await model.copyToPasteboard(item) }
    }

    /// Copy the Nth clip in the visible history (⌘1–9). Beside the detail it is
    /// selected too, so the action is visible; the stack stays on its list.
    private func copyClip(at index: Int) {
        let clips = model.visibleClips
        guard clips.indices.contains(index) else { return }
        if isSplit { open(clips[index].id) }
        Task { await model.copyToPasteboard(clips[index]) }
    }
}
