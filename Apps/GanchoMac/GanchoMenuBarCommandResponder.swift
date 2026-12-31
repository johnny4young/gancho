import AppKit

/// Performs menu-bar commands against the main app model.
///
/// The status item's menu calls this directly. Debug builds also route the UI
/// tests' content-free command notifications here, so both paths stay aligned.
@MainActor
extension GanchoMenuBarCommand {
    func perform(on model: AppModel) {
        if performPanelOrAction(on: model) { return }
        switch self {
        case .settings:
            model.settingsWindow.show(model: model)
        case .welcome:
            model.welcomeWindow.show(model: model)
        case .privacyCenter:
            model.privacyCenterWindow.show(model: model)
        case .library:
            model.libraryWindow.show(model: model)
        case .fixClipboardAccess:
            model.permissionWindow.show(model: model)
        case .quit:
            NSApplication.shared.terminate(nil)
        default:
            break
        }
    }

    private func performPanelOrAction(on model: AppModel) -> Bool {
        switch self {
        case .copyScreenText: model.copyScreenText()
        case .openPanel: model.panel.show(model: model)
        case .toggleCapture: model.togglePause()
        case .togglePrivateMode: model.togglePrivateMode()
        case .ignoreNextCopy: model.ignoreNextCopy()
        case .wrapped: model.exportWrapped()
        case .keyboardShortcuts: model.panel.showShortcuts(model: model)
        default: return false
        }
        return true
    }
}
