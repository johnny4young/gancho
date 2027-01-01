import AppKit
import GanchoDesign
import SwiftUI

/// A transient HUD shown after actions that otherwise give no feedback — paste
/// degraded to copy-only (with a one-tap "Enable" that triggers the system
/// Accessibility prompt), and pin/unpin. It floats above every app and is
/// **non-activating**: it must never steal key focus, because paste-back relies
/// on the target app keeping focus.
struct GanchoToast {
    enum Style {
        case success
        case suggestion
        case warning
        /// Something is underway and waiting on someone else — a purchase held
        /// for approval, say. Neither done nor wrong, so it must not borrow the
        /// checkmark or the warning triangle: both would misreport a normal
        /// flow the user cannot act on yet.
        case pending

        var symbol: String {
            switch self {
            case .success: "checkmark.circle.fill"
            case .suggestion: "sparkles"
            case .warning: "exclamationmark.triangle.fill"
            case .pending: "hourglass"
            }
        }

        var tint: Color {
            switch self {
            case .success: GanchoTokens.Palette.success
            case .suggestion: GanchoTokens.Palette.ink2
            case .warning: GanchoTokens.Palette.warning
            case .pending: GanchoTokens.Palette.ink2
            }
        }
    }

    // A resource (not a bare LocalizedStringKey) so the presenter can resolve the
    // localized string to a VoiceOver announcement, not just render it.
    let message: LocalizedStringResource
    /// What happens next, under the message.
    var detail: LocalizedStringResource?
    var style: Style = .success
    /// Optional one-tap follow-up (e.g. "Enable" → open Accessibility).
    var action: ToastAction?
}

struct ToastAction {
    let title: LocalizedStringKey
    /// Accessibility id for the action button, so UI tests can target a
    /// specific action (e.g. the delete Undo). Defaults to the shared id, so
    /// every existing toast keeps its previous identifier unchanged.
    var accessibilityIdentifier: String = "toast-action"
    /// An Undo also runs on ⌘Z in the panel and the Library while it shows.
    var isUndo = false
    let handler: @MainActor () -> Void

    static func undo(_ handler: @escaping @MainActor () -> Void) -> ToastAction {
        ToastAction(
            title: "Undo", accessibilityIdentifier: "toast-undo", isUndo: true, handler: handler)
    }
}

private struct ToastView: View {
    let toast: GanchoToast
    let onAction: @MainActor () -> Void

    var body: some View {
        HStack(spacing: GanchoTokens.Spacing.sm) {
            Image(systemName: toast.style.symbol)
                .foregroundStyle(ReadableInk(base: toast.style.tint))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xxs) {
                Text(toast.message)
                    .panelFont(.body, .medium)
                if let detail = toast.detail {
                    Text(detail)
                        .panelFont(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            if let action = toast.action {
                Button(action: onAction) {
                    HStack(spacing: GanchoTokens.Spacing.xxs) {
                        Text(action.title)
                        if action.isUndo {
                            Text(verbatim: "⌘Z").foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                    .panelFont(.body)
                }
                .ganchoTextButton()
                .accessibilityIdentifier(action.accessibilityIdentifier)
            }
        }
        .padding(.horizontal, GanchoTokens.Spacing.md)
        .padding(.vertical, GanchoTokens.Spacing.sm)
        .ganchoSurface(radius: GanchoTokens.Radius.md)
        // `.contain` (not `.combine`): the toast is an accessibility CONTAINER,
        // so its action button (e.g. the delete Undo, id `toast-undo`) stays a
        // separately reachable element — VoiceOver can navigate to it, and a UI
        // test can target it. `.combine` merged the button into the parent, hiding
        // it. The explicit announcement below still voices the message.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("gancho-toast")
    }
}

/// ⌘Z runs the visible toast's Undo. Disabled otherwise, so text fields keep
/// their own undo whenever no toast offers one.
struct ToastUndoShortcut: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Button("") {
            // Typing that can be undone wins; the toast keeps its own Undo button.
            if let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
                let undo = editor.undoManager, undo.canUndo
            {
                undo.undo()
            } else {
                model.toasts.performUndo()
            }
        }
        .keyboardShortcut("z", modifiers: .command)
        .disabled(model.toasts.visibleUndo == nil)
    }
}

@MainActor
@Observable
final class ToastPresenter {
    /// The button of the toast on screen; nil once it goes away.
    private(set) var visibleAction: ToastAction?
    /// The Undo of the toast on screen, which ⌘Z runs.
    var visibleUndo: ToastAction? { visibleAction?.isUndo == true ? visibleAction : nil }
    @ObservationIgnored private var panel: NSPanel?
    @ObservationIgnored private var dismissTask: Task<Void, Never>?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var shownCount = 0
    /// Where the toast rests; it starts a few points above as it arrives.
    @ObservationIgnored private var shownFrame: NSRect?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Show a toast top-center on the active screen. A new toast replaces any
    /// currently shown one and resets the auto-dismiss timer.
    /// - Returns: which toast this is, for `dismiss(_:)`.
    @discardableResult
    func show(_ toast: GanchoToast, duration: Duration? = nil) -> Int {
        shownCount += 1
        // A toast with an action (e.g. Undo) needs long enough to read AND reach
        // the button, far longer than a fire-and-forget confirmation. Callers can
        // still override; otherwise actionable toasts get 6s, plain ones 2.4s.
        var duration = duration ?? (toast.action != nil ? .seconds(6) : .seconds(2.4))
        #if DEBUG
            // A slow runner must not outlast the toast a test is still using.
            if CommandLine.arguments.contains("-hold-toasts-for-ui-test") {
                duration = .seconds(120)
            }
        #endif
        let host = NSHostingView(
            rootView: ToastView(toast: toast, onAction: { [weak self] in self?.performAction() })
                .frame(width: 360)
                // Keep width available for wrapping, but collapse the hosting
                // view's otherwise flexible height to the toast's ideal height.
                .fixedSize(horizontal: false, vertical: true)
                .environment(
                    \.ganchoOpaqueSurfaces, !PanelTranslucency.isEffective(in: defaults)
                )
                .ganchoTinted())
        host.layout()
        let size = host.fittingSize

        visibleAction = toast.action
        let panel = ensurePanel()
        panel.setContentSize(size)
        panel.contentView = host
        let origin = topCenterOrigin(for: size) ?? panel.frame.origin
        shownFrame = NSRect(origin: origin, size: size)
        NoticePanelMotion.present(panel, at: origin)

        // The toast lives in a non-activating panel VoiceOver never focuses, so a
        // blind user would otherwise get no confirmation that the action happened.
        // Speak it explicitly.
        let locale = AppLanguage.current.resolvedLocale
        let announcement = [toast.message, toast.detail].compactMap(\.self)
            .map { $0.string(in: locale) }
            .formatted(.list(type: .and, width: .narrow).locale(locale))
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: announcement,
                .priority: NSAccessibilityPriorityLevel.high.rawValue
            ])

        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.dismiss()
        }
        return shownCount
    }

    /// Hides one toast, unless a later one replaced it.
    func dismiss(_ toast: Int) {
        if toast == shownCount { dismiss() }
    }

    /// Where the toast sits while it shows, so a copy HUD can stack below it.
    var visibleFrame: NSRect? {
        panel?.isVisible == true ? shownFrame : nil
    }

    func dismiss() {
        dismissTask?.cancel()
        visibleAction = nil
        shownFrame = nil
        if let panel { NoticePanelMotion.dismiss(panel) }
    }

    /// Runs the visible toast's Undo, if there is one.
    func performUndo() {
        if visibleUndo != nil { performAction() }
    }

    /// Runs the button once: the toast still takes clicks while it fades out.
    func performAction() {
        guard let action = visibleAction else { return }
        visibleAction = nil
        action.handler()
        dismiss()
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered, defer: true)
        panel.setAccessibilityIdentifier("gancho-toast-panel")
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        self.panel = panel
        return panel
    }

    private func topCenterOrigin(for size: NSSize) -> NSPoint? {
        guard let visible = NSScreen.underPointer?.visibleFrame else { return nil }
        return NSPoint(
            x: visible.midX - size.width / 2,
            y: visible.maxY - size.height - GanchoTokens.Spacing.xl)
    }
}
