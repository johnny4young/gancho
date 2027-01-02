import AppKit

/// Performs menu-bar commands against the main app model.
///
/// The status item's menu calls this directly. Debug builds also route the UI
/// tests' content-free command notifications here, so both paths stay aligned.
@MainActor
extension GanchoMenuBarCommand {
    // One case per command.
    // swiftlint:disable:next cyclomatic_complexity
    func perform(on model: AppModel) {
        switch self {
        case .copyScreenText:
            model.copyScreenText()
        case .library:
            model.libraryWindow.show(model: model)
        case .openPanel:
            model.panel.show(model: model)
        case .toggleCapture:
            model.togglePause()
        case .togglePrivateMode:
            model.togglePrivateMode()
        case .ignoreNextCopy:
            model.ignoreNextCopy()
        case .settings:
            model.settingsWindow.show(model: model)
        case .welcome:
            model.welcomeWindow.show(model: model)
        case .privacyCenter:
            model.privacyCenterWindow.show(model: model)
        case .wrapped:
            model.exportWrapped()
        case .keyboardShortcuts:
            model.panel.showShortcuts(model: model)
        case .fixClipboardAccess:
            model.permissionWindow.show(model: model)
        case .quit:
            NSApplication.shared.terminate(nil)
        }
    }
}
