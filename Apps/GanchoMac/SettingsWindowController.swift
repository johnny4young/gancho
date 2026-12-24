import AppKit
import GanchoDesign
import SwiftUI

@MainActor
final class SettingsWindowController {
    private var window: NSWindow?

    /// Leaves an open window where it is instead of taking the focus.
    func showIfHidden(model: AppModel) {
        if window?.isVisible != true { show(model: model) }
    }

    func show(model: AppModel) {
        if let window {
            window.title = AppLanguage.localizedString("Settings")
        } else {
            let hosting = NSHostingController(
                rootView: SettingsView().environment(model).ganchoTinted())
            let created = NSWindow(contentViewController: hosting)
            created.title = AppLanguage.localizedString("Settings")
            created.styleMask = [.titled, .closable, .fullSizeContentView]
            // The sidebar runs under a transparent title bar, like the
            // system's Settings; the section title labels the content, so the
            // window title stays hidden.
            created.titleVisibility = .hidden
            created.titlebarAppearsTransparent = true
            created.isReleasedWhenClosed = false
            created.collectionBehavior = [.moveToActiveSpace]
            created.sizeToFitContentAndCenter()
            window = created
        }

        window?.bringToFront()
    }
}
