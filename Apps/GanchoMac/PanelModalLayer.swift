import GanchoDesign
import SwiftUI

/// The layer every card that opens over the panel or the peek sits on: one
/// backdrop behaviour and one entrance, so the overlays cannot each grow their own.
struct PanelModalLayer<Card: View>: View {
    enum Backdrop {
        /// For a card that takes over the panel.
        case dim
        /// For a card anchored to a control, over content that stays readable.
        case soft
    }

    let backdrop: Backdrop
    var alignment = Alignment.center
    /// A click outside the card. Empty for a question that waits for its own buttons.
    var onDismiss: () -> Void = {}
    @ViewBuilder var card: Card
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var dimming: Double {
        switch backdrop {
        case .dim: 0.18
        case .soft: colorScheme == .dark ? 0.22 : 0.08
        }
    }

    var body: some View {
        ZStack(alignment: alignment) {
            Color.black.opacity(dimming)
                .contentShape(.rect)
                .onTapGesture(perform: onDismiss)
                .accessibilityHidden(true)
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
