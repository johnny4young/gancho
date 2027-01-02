import GanchoKit
import SwiftUI

/// The history row at the top of the screen. Each width draws its own list, so
/// the one that replaces it after a resize opens at the same clip.
@MainActor final class HistoryScrollAnchor {
    fileprivate(set) var clipID: UUID?
    fileprivate var listTop: CGFloat = 0
}

/// Follows a history list's top edge, and scrolls it once to where the
/// previous width's list was.
private struct HistoryScrollRestorer: ViewModifier {
    let anchor: HistoryScrollAnchor
    /// At the first clip there is nothing to restore, and scrolling to it
    /// would hide the status rows above.
    let firstID: UUID?
    let rowCount: Int
    /// Read when this list is created, before its rows start reporting.
    @State private var pending: UUID?

    init(anchor: HistoryScrollAnchor, clips: [ClipItem]) {
        self.anchor = anchor
        firstID = clips.first?.id
        rowCount = clips.count
        _pending = State(initialValue: anchor.clipID)
    }

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content
                .onGeometryChange(for: CGFloat.self) {
                    $0.frame(in: .global).minY
                } action: {
                    anchor.listTop = $0
                }
                // Another list, after a filter say, starts where it starts.
                .onChange(of: rowCount) { _, _ in pending = nil }
                // Scrolling does nothing until the list has laid its rows out.
                .onScrollGeometryChange(for: Bool.self) {
                    $0.contentSize.height > $0.containerSize.height
                } action: { _, isScrollable in
                    guard isScrollable, let clipID = pending else { return }
                    pending = nil
                    if clipID != firstID { proxy.scrollTo(clipID, anchor: .top) }
                }
        }
    }
}

extension View {
    func restoresScroll(from anchor: HistoryScrollAnchor, clips: [ClipItem]) -> some View {
        modifier(HistoryScrollRestorer(anchor: anchor, clips: clips))
    }

    /// Reports this row while it is the one under the list's top edge.
    func tracksScroll(_ id: UUID, in anchor: HistoryScrollAnchor) -> some View {
        onGeometryChange(for: CGRect.self) {
            $0.frame(in: .global)
        } action: { frame in
            let top = anchor.listTop
            if frame.maxY > top, frame.minY <= top + frame.height / 2 { anchor.clipID = id }
        }
    }
}
