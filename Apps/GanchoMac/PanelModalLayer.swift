import GanchoDesign
import SwiftUI

/// The layer every card that opens over the panel or the peek sits on: one
/// backdrop behaviour and one entrance, so the overlays cannot each grow their own.
struct PanelModalLayer<Card: View>: View {
    enum Backdrop {
        /// Dims what is behind; a click on it dismisses.
        case dim
        /// Invisible; a click on it dismisses.
        case clear
        /// None: a question that waits for its own buttons.
        case none
    }

    let backdrop: Backdrop
    var alignment = Alignment.center
    var onDismiss: () -> Void = {}
    @ViewBuilder var card: Card
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: alignment) {
            if backdrop != .none {
                Color.black.opacity(backdrop == .dim ? 0.18 : 0)
                    .contentShape(.rect)
                    .onTapGesture(perform: onDismiss)
                    .accessibilityHidden(true)
            }
            card
        }
        // Unscaled: a card can hold a text field and a scroll view.
        .transition(
            GanchoMotion.replaceUnscaled(reduceMotion: reduceMotion)
                .combined(with: AnyTransition(InertWhileClosing())))
    }
}

/// A closing layer must not swallow the clicks meant for what is under it.
private struct InertWhileClosing: Transition {
    func body(content: Content, phase: TransitionPhase) -> some View {
        content.allowsHitTesting(phase != .didDisappear)
    }
}
