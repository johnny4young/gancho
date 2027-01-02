import GanchoKit
import SwiftUI

/// The root on every device: the split view where the width is regular, the
/// stack where it is compact (iPhone, a folded phone, a narrow iPad window).
/// Each shell goes away when the width changes, so what the user is doing lives
/// here: the open clip and its unsaved edit, the sheet and the list's place.
struct AdaptiveRootView: View {
    @Environment(IOSAppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var openClipID: UUID?
    /// A clip opened from a link, which the current list may not hold.
    @State private var linkedClip: ClipItem?
    @State private var draft = ClipDraft()
    @State private var activeSheet: CaptureSheet?
    @State private var scrollAnchor = HistoryScrollAnchor()
    /// Bound to the history search field so ⌘F can focus it from a hardware
    /// keyboard (Magic Keyboard / Smart Keyboard Folio).
    @FocusState private var searchFocused: Bool

    private var isSplit: Bool { horizontalSizeClass == .regular }

    var body: some View {
        Group {
            if isSplit {
                IPadSplitView(
                    selectedID: $openClipID, linkedClip: $linkedClip, draft: $draft,
                    activeSheet: $activeSheet, searchFocused: $searchFocused,
                    scrollAnchor: scrollAnchor)
            } else {
                CaptureView(
                    openClipID: $openClipID, linkedClip: linkedClip, draft: $draft,
                    activeSheet: $activeSheet, searchFocused: $searchFocused,
                    scrollAnchor: scrollAnchor)
            }
        }
        .onChange(of: openClipID) { _, id in
            draft = ClipDraft()
            if linkedClip?.id != id { linkedClip = nil }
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
                linkedClip = isSplit ? nil : clip
                openClipID = clip.id
            }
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
        guard let openClipID else { return }
        let linked = linkedClip.flatMap { $0.id == openClipID ? $0 : nil }
        guard let item = model.visibleClips.first(where: { $0.id == openClipID }) ?? linked
        else { return }
        Task { await model.copyToPasteboard(item) }
    }

    /// Copy the Nth clip in the visible history (⌘1–9). Beside the detail it is
    /// selected too, so the action is visible; the stack stays on its list.
    private func copyClip(at index: Int) {
        let clips = model.visibleClips
        guard clips.indices.contains(index) else { return }
        if isSplit { openClipID = clips[index].id }
        Task { await model.copyToPasteboard(clips[index]) }
    }
}
