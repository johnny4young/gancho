import AppKit
import GanchoAppCore
import GanchoDesign
import SwiftUI

@MainActor
final class LibraryWindowController {
    private var window: NSWindow?

    /// The cached window keeps its view alive while closed or minimized.
    var isVisible: Bool { window?.isVisible == true }

    func owns(_ object: Any?) -> Bool { window != nil && (object as? NSWindow) === window }

    func show(model: AppModel) {
        model.panel.hide()
        if window == nil {
            let hosting = NSHostingController(
                rootView: LibraryView().environment(model).ganchoTinted())
            let created = NSWindow(contentViewController: hosting)
            // The sidebar runs under the traffic lights; the hidden title still
            // names the window for VoiceOver and the Window menu.
            created.title = AppLanguage.localizedString("Library")
            created.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
            created.collectionBehavior = [.moveToActiveSpace]
            created.titleVisibility = .hidden
            created.titlebarAppearsTransparent = true
            created.isReleasedWhenClosed = false
            // Open roomy and never let it shrink below the two-pane layout's needs.
            created.setContentSize(NSSize(width: 960, height: 640))
            created.contentMinSize = LibraryView.minimumSize
            created.center()
            #if DEBUG
                // XCTest window screenshots can fail on negative-coordinate displays.
                // Only opt-in, disposable fixtures use the primary screen.
                if CommandLine.arguments.contains("-place-library-for-ui-test"),
                    StoreBootstrap.request() != .production,
                    let frame = NSScreen.screens.first?.visibleFrame
                {
                    // Snapshots render at the size the design board is drawn at.
                    if CommandLine.arguments.contains("-library-board-size-for-ui-test") {
                        created.setContentSize(NSSize(width: 1200, height: 860))
                    }
                    created.setFrameTopLeftPoint(
                        NSPoint(x: frame.minX + 40, y: frame.maxY - 40))
                }
            #endif
            window = created
        }
        window?.bringToFront()
        // The window is cached, so the view's `.task` runs once; presenting is
        // the retry the failed-load message promises.
        model.reloadSavedFilters()
        NotificationCenter.default.post(name: .ganchoLibraryDidShow, object: window)
    }
}

extension Notification.Name {
    static let ganchoLibraryDidShow = Notification.Name("gancho-library-did-show")
}
