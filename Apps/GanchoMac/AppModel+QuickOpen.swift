import AppKit
import Foundation
import GanchoAppCore
import GanchoKit

extension AppModel {
    /// Opens an `http`/`https` URL clip in the default browser after loading its
    /// full stored content (never trusting truncated previews).
    func openInBrowser(_ item: ClipItem, dismissesMainPanel: Bool) {
        guard !previewsHidden, !pendingDeletionIDs.contains(item.id),
            !ClipSafePresentation.requiresMasking(item)
        else { return }
        Task { @MainActor in
            guard let target = await resolveQuickOpenTarget(for: item),
                case .url(let url) = target
            else {
                toasts.show(GanchoToast(message: "Could not open URL", style: .warning))
                return
            }
            let opened = performBrowserOpen(url)
            guard opened else {
                toasts.show(GanchoToast(message: "Could not open URL", style: .warning))
                return
            }
            if dismissesMainPanel {
                panel.noteCompletedAction(dismissesPanel: true)
                panel.hide()
            }
        }
    }

    /// Reveals local file reference(s) or a single-line local file path in Finder.
    /// Existence checks run off the main actor; files are revealed, never executed.
    func revealInFinder(_ item: ClipItem, dismissesMainPanel: Bool) {
        guard !previewsHidden, !pendingDeletionIDs.contains(item.id),
            !ClipSafePresentation.requiresMasking(item)
        else { return }
        Task { @MainActor in
            guard let target = await resolveQuickOpenTarget(for: item),
                case .localPaths(let urls) = target
            else {
                toasts.show(GanchoToast(message: "File no longer exists", style: .warning))
                return
            }
            let existing = await Task.detached(priority: .userInitiated) {
                urls.filter {
                    FileManager.default.fileExists(atPath: $0.path(percentEncoded: false))
                }
            }.value
            guard !previewsHidden, !pendingDeletionIDs.contains(item.id),
                let latest = try? await visibleItem(id: item.id),
                ClipSafeDelivery.isEligible(latest),
                !previewsHidden, !pendingDeletionIDs.contains(item.id)
            else { return }
            guard !existing.isEmpty else {
                toasts.show(GanchoToast(message: "File no longer exists", style: .warning))
                return
            }
            performFinderReveal(existing)
            if dismissesMainPanel {
                panel.noteCompletedAction(dismissesPanel: true)
                panel.hide()
            }
        }
    }

    private func resolveQuickOpenTarget(for item: ClipItem) async -> ClipQuickOpenTarget? {
        guard !previewsHidden, !pendingDeletionIDs.contains(item.id) else { return nil }
        let target = await ClipQuickOpenTarget.load(
            id: item.id, metadata: { try await self.visibleItem(id: $0) },
            content: { try await self.store.content(for: $0) })
        guard !previewsHidden, !pendingDeletionIDs.contains(item.id) else { return nil }
        return target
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
