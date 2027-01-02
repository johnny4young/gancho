import SwiftUI

/// The three columns. An open iPhone Duo has room for two of them, or one when
/// held upright, and there the system can show the detail alone: an empty
/// screen while no clip is open. This keeps the history in reach.
struct HistorySplitView<Sidebar: View, Content: View, Detail: View>: View {
    let openClipID: UUID?
    /// Goes up with every tap on a clip, the open one included.
    let pickCount: Int
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let content: () -> Content
    @ViewBuilder let detail: () -> Detail
    @State private var columns = NavigationSplitViewVisibility.doubleColumn
    @State private var historyCoversClip = false

    var body: some View {
        // Not a layout choice: with a binding, an iPad in landscape starts
        // without its sidebar.
        if UIDevice.current.userInterfaceIdiom == .pad {
            NavigationSplitView(sidebar: sidebar, content: content, detail: detail)
        } else {
            NavigationSplitView(
                columnVisibility: $columns, sidebar: sidebar, content: content, detail: detail
            )
            .onGeometryChange(for: Bool.self) {
                // The whole window: the camera side takes some of the wide screen.
                $0.size.width + $0.safeAreaInsets.leading + $0.safeAreaInsets.trailing < 900
            } action: {
                historyCoversClip = $0
                showWhatMatters()
            }
            .onChange(of: openClipID) { _, _ in showWhatMatters() }
            .onChange(of: pickCount) { _, _ in showWhatMatters() }
            // The system hides the history by itself after a rotation.
            .onChange(of: columns) { _, new in
                if new == .detailOnly { showWhatMatters() }
            }
        }
    }

    private func showWhatMatters() {
        columns = historyCoversClip && openClipID != nil ? .detailOnly : .doubleColumn
    }
}
