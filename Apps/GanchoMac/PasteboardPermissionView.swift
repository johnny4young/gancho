import AppKit
import ClipboardCore
import GanchoDesign
import GanchoKit
import SwiftUI

/// The pasteboard-permission walkthrough (macOS 27 enforcement readiness,
/// built from the privacy spike's verified matrix). Permission framed as
/// TRUST: Gancho shows exactly when it reads — the Privacy Center proves it.
///
/// Spike corrections baked in: a working deep link DOES exist
/// (`Privacy_Pasteboard`, verified live on 26.5), and permission changes
/// require relaunching the app ("Quit & Reopen") — the copy says so.
struct PasteboardPermissionView: View {
    @Environment(AppModel.self) private var model
    @State private var verdict: PasteboardAccessVerdict = .allowed

    var body: some View {
        VStack(spacing: GanchoTokens.Spacing.md) {
            switch verdict {
            case .allowed:
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 44)).foregroundStyle(GanchoTokens.Palette.ink2)
                    .accessibilityHidden(true)
                Text("Clipboard access is active")
                    .font(.title2.bold())
                Text(
                    "Gancho can capture your copies. You can audit every read in the Privacy Center."
                )
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
            case .ask:
                Image(systemName: "questionmark.circle")
                    .font(.system(size: 44)).foregroundStyle(GanchoTokens.Palette.warningInk)
                    .accessibilityHidden(true)
                Text("macOS will ask before Gancho reads")
                    .font(.title2.bold())
                Text(
                    // swiftlint:disable:next line_length
                    "Your Mac is set to confirm clipboard reads. To capture automatically, allow Gancho in System Settings → Privacy & Security → Paste from Other Apps, then relaunch Gancho (macOS applies the change on relaunch)."
                )
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
                settingsButton
            case .denied:
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 44)).foregroundStyle(GanchoTokens.Palette.danger)
                    .accessibilityHidden(true)
                Text("Clipboard access is off")
                    .font(.title2.bold())
                Text(
                    // swiftlint:disable:next line_length
                    "Gancho still works in manual mode: your history stays searchable and you can capture via the share sheet on iPhone. To re-enable automatic capture, allow Gancho in System Settings and relaunch."
                )
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
                settingsButton
            }

            Text("Why a permission? So you can see exactly when we read your clipboard.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            ActionButton(
                "Open Privacy Center", systemImage: "lock.shield",
                identifier: "permission-privacy-center"
            ) {
                model.privacyCenterWindow.show(model: model)
            }
        }
        .padding(GanchoTokens.Spacing.xl)
        .frame(width: 480)
        .accessibilityIdentifier("pasteboard-permission")
        .task {
            verdict = SystemPasteboardAccessPolicy().currentVerdict()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled else { break }
                verdict = SystemPasteboardAccessPolicy().currentVerdict()
                model.recheckPasteboardAccess()
            }
        }
    }

    private var settingsButton: some View {
        ActionButton(
            "Open System Settings", systemImage: "gear",
            identifier: "open-pasteboard-settings"
        ) {
            // Deep link VERIFIED live by the privacy spike on macOS 26.5.
            NSWorkspace.shared.open(
                URL(
                    string:
                        "x-apple.systempreferences:com.apple.preference.security?Privacy_Pasteboard"
                )!)
        }
    }
}

@MainActor
final class PasteboardPermissionWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?

    func show(model: AppModel) {
        if let window, window.isVisible {
            window.bringToFront()
            return
        }
        let hosting = NSHostingController(
            rootView: PasteboardPermissionView().environment(model).ganchoTinted())
        if let window {
            window.title = AppLanguage.localizedString("Clipboard Access")
            window.contentViewController = hosting
            window.sizeToFitContentAndCenter()
        } else {
            let created = NSWindow(contentViewController: hosting)
            created.title = AppLanguage.localizedString("Clipboard Access")
            created.styleMask = [.titled, .closable]
            created.isReleasedWhenClosed = false
            created.collectionBehavior = [.moveToActiveSpace]
            created.delegate = self
            created.sizeToFitContentAndCenter()
            window = created
        }
        window?.bringToFront()
    }

    func close() {
        window?.orderOut(nil)
        window?.contentViewController = nil
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentViewController = nil
    }
}
