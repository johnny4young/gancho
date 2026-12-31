import GanchoAppCore
import GanchoKit
import SwiftUI
import UIKit

/// Hosts the iOS root navigation shells and owns their shared navigation state
/// so folding/unfolding (or resizing on iPad) preserves the open clip, active
/// sheet, and deep-link fallback without modifying `IOSAppModel`.
struct AdaptiveRootView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var selectedID: UUID?
    @State private var path: [UUID] = []
    @State private var deepLinkedClips: [UUID: ClipItem] = [:]
    @State private var activeSheet: CaptureSheet?
    @State private var sidebarVisible = false
    @State private var previousMode: IOSLayoutMode?

    private var layoutMode: IOSLayoutMode {
        IOSLayoutMode.resolve(
            horizontalSizeClass: mappedSizeClass,
            isPadIdiom: UIDevice.current.userInterfaceIdiom == .pad)
    }

    private var mappedSizeClass: IOSHorizontalSizeClass {
        switch horizontalSizeClass {
        case .compact: .compact
        case .regular: .regular
        default: .unspecified
        }
    }

    var body: some View {
        Group {
            switch layoutMode {
            case .split:
                IPadSplitView(
                    selectedID: $selectedID,
                    deepLinkedClips: $deepLinkedClips,
                    activeSheet: $activeSheet,
                    sidebarVisible: $sidebarVisible,
                    onDeleteClip: handleDeletedClip)
            case .compact:
                CaptureView(
                    activeSheet: $activeSheet,
                    path: $path,
                    deepLinkedClips: $deepLinkedClips,
                    onDeleteClip: handleDeletedClip)
            }
        }
        .onChange(of: layoutMode, initial: true) { _, nextMode in
            defer { previousMode = nextMode }
            guard let previousMode else { return }
            let nextState = IOSLayoutMode.transition(
                from: previousMode,
                to: nextMode,
                selectedID: selectedID,
                path: path)
            selectedID = nextState.selectedID
            path = nextState.path
        }
        .onChange(of: path) { _, newPath in
            // Mirror compact push/pop back into selectedID so unfolding after
            // backing out does not resurrect a dismissed clip.
            guard previousMode == .compact, layoutMode == .compact else { return }
            selectedID = newPath.last
        }
    }

    private func handleDeletedClip(_ id: UUID) {
        let next = IOSLayoutMode.removingDeleted(
            id,
            selectedID: selectedID,
            path: path,
            deepLinked: deepLinkedClips)
        selectedID = next.selectedID
        path = next.path
        deepLinkedClips = next.deepLinked
    }
}
