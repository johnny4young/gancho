import AppKit
import Foundation
import GanchoAppCore
import GanchoKit

extension AppModel {
    /// Opens an `http`/`https` URL clip in the default browser after loading its
    /// full stored content (never trusting truncated previews).
    func openInBrowser(_ item: ClipItem, dismissesMainPanel: Bool) {
        guard !previewsHidden, !pendingDeletionIDs.contains(item.id),
            !ClipSafePresentation.requiresMasking(item),
            let ticket = quickOpenGuard.begin(.openURL, presentation: panel.presentationCount)
        else { return }
        Task { @MainActor in
            defer { quickOpenGuard.finish(ticket) }
            switch await resolveQuickOpenTarget(for: item) {
            case .target(.url(let url)):
                if performBrowserOpen(url) {
                    dismissPanelIfStillPresented(ticket, dismissesMainPanel)
                } else {
                    toasts.show(GanchoToast(message: "Could not open URL", style: .warning))
                }
            case .unavailable:
                toasts.show(GanchoToast(message: "Clip unavailable", style: .warning))
            case .hidden:
                return
            default:
                toasts.show(GanchoToast(message: "Could not open URL", style: .warning))
            }
        }
    }

    /// Reveals local file reference(s) or a single-line local file path in Finder.
    /// Existence checks run off the main actor; files are revealed, never executed.
    func revealInFinder(_ item: ClipItem, dismissesMainPanel: Bool) {
        guard !previewsHidden, !pendingDeletionIDs.contains(item.id),
            !ClipSafePresentation.requiresMasking(item),
            let ticket = quickOpenGuard.begin(
                .revealInFinder, presentation: panel.presentationCount)
        else { return }
        Task { @MainActor in
            defer { quickOpenGuard.finish(ticket) }
            switch await resolveQuickOpenTarget(for: item) {
            case .target(.localPaths(let urls)):
                let existing = await Task.detached(priority: .userInitiated) {
                    urls.filter {
                        FileManager.default.fileExists(atPath: $0.path(percentEncoded: false))
                    }
                }.value
                guard !previewsHidden, !pendingDeletionIDs.contains(item.id) else { return }
                guard let latest = try? await visibleItem(id: item.id),
                    ClipSafeDelivery.isEligible(latest),
                    !previewsHidden, !pendingDeletionIDs.contains(item.id)
                else {
                    toasts.show(GanchoToast(message: "Clip unavailable", style: .warning))
                    return
                }
                guard !existing.isEmpty else {
                    toasts.show(GanchoToast(message: "File no longer exists", style: .warning))
                    return
                }
                performFinderReveal(existing)
                dismissPanelIfStillPresented(ticket, dismissesMainPanel)
            case .hidden:
                return
            default:
                toasts.show(GanchoToast(message: "Clip unavailable", style: .warning))
            }
        }
    }

    /// Hides the panel only if it is still the presentation the action started in.
    private func dismissPanelIfStillPresented(
        _ ticket: QuickOpenGuard.Ticket, _ dismissesMainPanel: Bool
    ) {
        guard dismissesMainPanel,
            quickOpenGuard.mayDismissPanel(ticket, presentation: panel.presentationCount)
        else { return }
        panel.noteCompletedAction(dismissesPanel: true)
        panel.hide()
    }

    private enum QuickOpenResolution {
        case target(ClipQuickOpenTarget)
        case unavailable
        case notActionable
        /// Previews were hidden or the clip is pending deletion: stay silent.
        case hidden
    }

    private func resolveQuickOpenTarget(for item: ClipItem) async -> QuickOpenResolution {
        guard !previewsHidden, !pendingDeletionIDs.contains(item.id) else { return .hidden }
        let outcome = await ClipQuickOpenTarget.load(
            id: item.id, metadata: { try await self.visibleItem(id: $0) },
            content: { try await self.store.content(for: $0) })
        guard !previewsHidden, !pendingDeletionIDs.contains(item.id) else { return .hidden }
        switch outcome {
        case .target(let target): return .target(target)
        case .unavailable: return .unavailable
        case .notActionable: return .notActionable
        }
    }

    private func performBrowserOpen(_ url: URL) -> Bool {
        #if DEBUG
            if CommandLine.arguments.contains("-ui-test-paste-sink") {
                return true
            }
        #endif
        return NSWorkspace.shared.open(url)
    }

    private func performFinderReveal(_ urls: [URL]) {
        #if DEBUG
            if CommandLine.arguments.contains("-ui-test-paste-sink") {
                return
            }
        #endif
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }
}
