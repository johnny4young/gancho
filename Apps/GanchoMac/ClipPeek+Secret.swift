import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

extension ClipPeek {
    /// A secret gets its own hero, except while previews are hidden (sharing,
    /// private mode), which keeps the plain mask and no reveal.
    var showsSecretHero: Bool {
        ClipSafePresentation.requiresMasking(item) && !model.previewsHidden
    }

    var secretSection: some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.sm) {
            PeekSecretHero(
                item: item,
                countdown: Countdown(
                    item: item, lifetime: model.retentionPolicy.sensitiveLifetime),
                revealedText: secretText, reveal: secretReveal,
                policyRevision: model.secretPolicyRevision,
                loadSummary: { await model.detectedSecretSummary(for: item) },
                actions: {
                    FlowLayout(spacing: 6) {
                        ForEach(Array(secretActions.enumerated()), id: \.element.id) {
                            offset, action in
                            actionButton(action, index: secretStartIndex + offset, style: .inline)
                        }
                    }
                })
            Spacer(minLength: 0)
        }
    }

    var secretStartIndex: Int {
        shownDockActions.count
    }

    /// A secret's timed reveal, Not a secret, and Delete now; no reveal and no
    /// Not a secret while the screen is shared.
    var secretActions: [PeekAction] {
        guard showsSecretHero else { return [] }
        let reveal =
            secretText == nil
            ? PeekAction(
                id: "peek-reveal-button", title: "Reveal for 10 s", symbol: "eye", shortcut: "⌘R"
            ) { startSecretReveal() }
            : PeekAction(
                id: "peek-hide-button", title: "Hide", symbol: "eye.slash", shortcut: "⌘R"
            ) { endSecretReveal() }
        let notSecret = PeekAction(
            id: "peek-not-secret", title: "Not a secret", symbol: "lock.open"
        ) {
            endSecretReveal()
            model.beginNotSecretFlow(item)
        }
        let delete = PeekAction(
            id: "peek-delete-now", title: "Delete now", symbol: "trash", isDestructive: true
        ) { model.delete(item) }
        let canReveal = item.kind != .image && (model.secretRevealAllowed || secretText != nil)
        var actions: [PeekAction] = []
        if canReveal { actions.append(reveal) }
        if item.isSensitive, item.kind != .image, model.secretRevealAllowed {
            actions.append(notSecret)
        }
        actions.append(delete)
        return actions
    }

    /// ⌘R: reveal, or hide again; nothing where no reveal is offered.
    func toggleSecretReveal() {
        secretActions.first { $0.id == "peek-reveal-button" || $0.id == "peek-hide-button" }?.run()
    }

    func startSecretReveal() {
        let request = secretHideCount
        Task {
            guard let text = await model.revealedSecretText(item), request == secretHideCount,
                model.secretRevealAllowed
            else { return }
            secretText = text
            secretReveal.reveal(at: .now)
        }
    }

    func endSecretReveal() {
        secretHideCount += 1
        secretReveal.hide()
        secretText = nil
        ocrRevealSecret = false
    }

    func recordViewportHeight(_ height: CGFloat) {
        guard height > 0, abs(viewportHeight - height) > 0.5 else { return }
        viewportHeight = height
    }

    /// Room a non-preview stage keeps above the Information block, so it fills a
    /// tall viewport while a short one scrolls.
    var nonPreviewStageMinHeight: CGFloat {
        max(120, viewportHeight - 104)
    }

    func nonPreviewScrollViewport<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: GanchoTokens.Spacing.sm) {
                content()
                informationSection
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(.bottom, GanchoTokens.Spacing.xs)
        }
        .onGeometryChange(for: CGFloat.self) {
            $0.size.height
        } action: { height in
            recordViewportHeight(height)
        }
    }
}
