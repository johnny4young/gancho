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
            guard let outcome = await resolveQuickOpenTarget(for: item) else { return }
            if let toast = QuickOpenGuard.Action.openURL.toast(for: outcome) {
                showQuickOpenToast(toast)
            } else if case .target(.url(let url)) = outcome {
                if performBrowserOpen(url) {
                    dismissPanelIfStillPresented(ticket, dismissesMainPanel)
                } else {
                    showQuickOpenToast(.couldNotOpenURL)
                }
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
            guard let outcome = await resolveQuickOpenTarget(for: item) else { return }
            if let toast = QuickOpenGuard.Action.revealInFinder.toast(for: outcome) {
                showQuickOpenToast(toast)
            } else if case .target(.localPaths(let urls)) = outcome {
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
                    showQuickOpenToast(.clipUnavailable)
                    return
                }
                guard !existing.isEmpty else {
                    toasts.show(GanchoToast(message: "File no longer exists", style: .warning))
                    return
                }
                performFinderReveal(existing)
                dismissPanelIfStillPresented(ticket, dismissesMainPanel)
            }
        }
    }

    private func showQuickOpenToast(_ toast: QuickOpenToast) {
        let message: LocalizedStringResource
        switch toast {
        case .clipUnavailable: message = "Clip unavailable"
        case .couldNotOpenURL: message = "Could not open URL"
        case .noFileToReveal: message = "No file to reveal"
        }
        toasts.show(GanchoToast(message: message, style: .warning))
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

    /// Nil when previews were hidden or the clip is pending deletion: stay silent.
    private func resolveQuickOpenTarget(
        for item: ClipItem
    ) async -> ClipQuickOpenTarget.LoadOutcome? {
        guard !previewsHidden, !pendingDeletionIDs.contains(item.id) else { return nil }
        let outcome = await ClipQuickOpenTarget.load(
            id: item.id, metadata: { try await self.visibleItem(id: $0) },
            content: { try await self.store.content(for: $0) })
        guard !previewsHidden, !pendingDeletionIDs.contains(item.id) else { return nil }
        return outcome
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
