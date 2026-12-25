import AppKit
import GanchoAppCore
import GanchoDesign
import SwiftUI

struct ManualOCRReview: View {
    @Environment(AppModel.self) private var model
    private let isSensitive: Bool
    @State private var draft: String
    @State private var isRevealed = false
    @State private var isWorking = false
    @State private var failed = false
    /// The source clip went away mid-review. Distinct from `failed`: retrying
    /// cannot help, so the buttons go away and the draft is kept on screen for
    /// the user to salvage by hand.
    @State private var sourceGone = false
    /// Which source vanished, captured before `cancel()` clears `itemID`.
    /// Screen OCR has no clip, so the clip wording would name something the
    /// user never had.
    @State private var sourceWasClip = true
    @State private var clipboardChanged = false
    @State private var actionTask: Task<Void, Never>?

    private var isMasked: Bool { isSensitive && !isRevealed }

    init(text: String, isSensitive: Bool) {
        self.isSensitive = isSensitive
        _draft = State(initialValue: text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // The window title already says "Review recognized text"; repeating
            // it as a headline only spent a line the text could use.
            Text("Changes stay here until you copy or save them.")
                .font(.callout).foregroundStyle(.secondary)
            if isMasked {
                VStack(spacing: 12) {
                    Text("Text contains a secret — review before copying")
                        .foregroundStyle(.secondary)
                    if model.secretRevealAllowed {
                        Button("Reveal", systemImage: "eye", action: reveal)
                            .accessibilityIdentifier("ocr-review-reveal")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let shape = RoundedRectangle(
                    cornerRadius: GanchoTokens.Radius.sm, style: .continuous)
                TextEditor(text: $draft)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .accessibilityLabel(Text("Recognized text"))
                    .accessibilityIdentifier("ocr-review-text")
                    .padding(4)
                    .background(GanchoTokens.Palette.controlFill, in: shape)
                    .clipShape(shape)
                    .overlay(
                        shape.strokeBorder(
                            GanchoTokens.Palette.hairline2,
                            lineWidth: GanchoTokens.Stroke.hairline
                        )
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    )
                    .disabled(isWorking)
            }
            if clipboardChanged {
                Text("Text ready — clipboard unchanged").foregroundStyle(.secondary)
            }
            if sourceGone {
                Text(
                    sourceWasClip
                        ? "The source clip is no longer available. Copy the text you need before closing."
                        : "The screen region is no longer available. Copy the text you need before closing."
                )
                .foregroundStyle(GanchoTokens.Palette.danger).accessibilityIdentifier(
                    "ocr-review-error")
            } else if failed {
                Text("This action couldn’t be completed. Check the source and try again.")
                    .foregroundStyle(GanchoTokens.Palette.danger).accessibilityIdentifier(
                        "ocr-review-error")
            }
            HStack {
                Button("Close") { model.manualOCRWindow.close() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("ocr-review-close")
                Spacer()
                if isWorking { ProgressView().controlSize(.small) }
                if isSensitive && !isMasked {
                    Button("Hide", systemImage: "eye.slash", action: hide)
                        .accessibilityIdentifier("ocr-review-hide")
                }
                if !sourceGone && !isMasked {
                    Button("Save as clip") { run(save: true) }
                        .accessibilityIdentifier("ocr-review-save")
                    Button("Copy text") { run(save: false) }
                        .keyboardShortcut(.defaultAction)
                        .ganchoButtonStyle(.primary)
                        .accessibilityIdentifier("ocr-review-copy")
                }
            }
            .buttonStyle(GanchoButtonStyle(.secondary))
            .disabled(isWorking)
        }
        .padding(20).frame(minWidth: 420, minHeight: 280)
        .onChange(of: model.preferences.isPrivateModePaused) { _, paused in
            if paused {
                isRevealed = false
                model.manualOCRWindow.close()
            }
        }
        .onChange(of: model.sharingAppName) { _, sharing in
            if sharing != nil {
                isRevealed = false
                model.manualOCRWindow.close()
            }
        }
        .onChange(of: model.previewsHidden) { _, hidden in
            if hidden {
                isRevealed = false
                model.manualOCRWindow.close()
            }
        }
        .onDisappear {
            actionTask?.cancel()
            actionTask = nil
            draft = ""
        }
    }

    private func reveal() {
        guard model.secretRevealAllowed else { return }
        isRevealed = true
    }
    private func hide() { isRevealed = false }

    private func run(save: Bool) {
        guard !isMasked else { return }
        isWorking = true
        failed = false
        clipboardChanged = false
        actionTask = Task {
            defer {
                isWorking = false
                actionTask = nil
            }
            if save {
                let validated = await model.manualOCR.reviewedText(draft)
                guard !Task.isCancelled else { return }
                guard let text = validated else {
                    rejectSource()
                    return
                }
                guard await model.saveManualText(text) else {
                    failed = true
                    return
                }
            } else {
                let result = await model.manualOCR.copyReviewedText(
                    draft, clipboardRevision: { model.copier.revision },
                    copy: { model.writeManualText($0, concealed: isSensitive) })
                guard !Task.isCancelled else { return }
                switch result {
                case .copied: break
                case .clipboardChanged:
                    clipboardChanged = true
                    return
                case .unavailable:
                    rejectSource()
                    return
                }
            }
            guard !Task.isCancelled else { return }
            model.manualOCRWindow.close()
        }
    }

    /// The source stopped permitting reuse mid-review. Cancel the session, but
    /// KEEP the draft on screen: it is the user's own typing plus the only copy
    /// of a result that was never written anywhere, and clearing it leaves an
    /// empty editor under a message telling them to try again with nothing.
    private func rejectSource() {
        // Read the source kind BEFORE cancelling: `cancel()` clears `itemID`.
        sourceWasClip = model.manualOCR.itemID != nil
        model.manualOCR.cancel()
        sourceGone = true
    }
}

@MainActor final class ManualOCRWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private weak var model: AppModel?
    private var restorePanel = false
    var isVisible: Bool { window?.isVisible == true }

    func show(model: AppModel) {
        guard !model.manualOCR.text.isEmpty else { return }
        // A second show() would orphan the first window while staying its
        // delegate, so closing the orphan later would cancel the live session and
        // nil out the reference to the window still on screen. Reuse instead.
        if let window {
            window.bringToFront()
            return
        }
        self.model = model
        restorePanel = model.panel.isVisible
        model.panel.hide()
        let hosting = NSHostingController(
            rootView: ManualOCRReview(
                text: model.manualOCR.text, isSensitive: model.manualOCR.isSensitive
            ).environment(model).ganchoTinted())
        let created = NSWindow(contentViewController: hosting)
        created.title = AppLanguage.localizedString("Review recognized text")
        created.styleMask = [.titled, .closable, .resizable]
        created.isReleasedWhenClosed = false
        created.collectionBehavior = [.moveToActiveSpace]
        created.setContentSize(NSSize(width: 560, height: 400))
        created.contentMinSize = NSSize(width: 420, height: 280)
        created.center()
        created.delegate = self
        window = created
        created.bringToFront()
    }

    func close() { window?.close() }

    func windowWillClose(_ notification: Notification) {
        model?.manualOCR.cancel()
        if restorePanel, let model { model.panel.show(model: model) }
        restorePanel = false
        window?.contentViewController = nil
        window = nil
        model = nil
    }
}
