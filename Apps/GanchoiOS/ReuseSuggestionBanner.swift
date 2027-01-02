import GanchoDesign
import GanchoKit
import SwiftUI

/// A single local curation prompt produced after demonstrated reuse. It carries
/// metadata only; clipboard content never enters presentation state.
struct ReuseSuggestion: Identifiable, Equatable {
    enum Destination: Equatable {
        case board(Pinboard)
        case snippet
    }

    let item: ClipItem
    let destination: Destination

    var id: UUID { item.id }
}

/// Non-modal, dismissible action surface shared by the iPhone and iPad shells.
/// It sits above the current screen rather than interrupting copy with a sheet.
struct ReuseSuggestionBanner: View {
    let suggestion: ReuseSuggestion
    let onAccept: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: GanchoTokens.Spacing.sm) {
            Image(systemName: "sparkles")
                .foregroundStyle(GanchoTokens.Palette.ink2)
                .accessibilityHidden(true)
            message
                .font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(actionTitle, action: onAccept)
                .ganchoButtonStyle(.primary)
                .controlSize(.small)
                .frame(minHeight: GanchoTokens.HitTarget.touch)
                .accessibilityLabel(Text(actionAccessibilityLabel))
                .accessibilityIdentifier("reuse-suggestion-action")
            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .frame(width: GanchoTokens.HitTarget.touch, height: GanchoTokens.HitTarget.touch)
            .accessibilityLabel(Text("Dismiss"))
            .accessibilityIdentifier("reuse-suggestion-dismiss")
        }
        .captureBanner()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reuse-suggestion")
    }

    @ViewBuilder private var message: some View {
        switch suggestion.destination {
        case .board(let board):
            Text("Add to \(board.name)?")
        case .snippet:
            Text("Used 3 times — save as a snippet?")
        }
    }

    private var actionTitle: LocalizedStringKey {
        switch suggestion.destination {
        case .board: "Add"
        case .snippet: "Save"
        }
    }

    private var actionAccessibilityLabel: LocalizedStringKey {
        switch suggestion.destination {
        case .board: "Add"
        case .snippet: "Save as snippet"
        }
    }
}

/// Reserve space inside the history column, above its native bottom toolbar.
/// Applying this outside NavigationStack covers the search and Paste controls.
private struct ReuseSuggestionInset: ViewModifier {
    @Environment(IOSAppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let suggestion = model.reuseSuggestion {
                    ReuseSuggestionBanner(
                        suggestion: suggestion,
                        onAccept: { Task { await model.acceptReuseSuggestion() } },
                        onDismiss: { model.dismissReuseSuggestion() }
                    )
                    .transition(
                        GanchoMotion.travel(
                            .move(edge: .bottom).combined(with: .opacity),
                            reduceMotion: reduceMotion))
                }
            }
            .animation(
                GanchoMotion.smooth(reduceMotion: reduceMotion), value: model.reuseSuggestion)
    }
}

extension View {
    func reuseSuggestionInset() -> some View { modifier(ReuseSuggestionInset()) }

    /// The raised card every banner above the bottom bar sits on.
    func captureBanner() -> some View {
        padding(GanchoTokens.Spacing.sm)
            .background(
                .regularMaterial,
                in: RoundedRectangle(cornerRadius: GanchoTokens.Radius.md, style: .continuous)
            )
            .ganchoElevation(.raised)
            .padding(.horizontal, GanchoTokens.Spacing.sm)
            .padding(.bottom, GanchoTokens.Spacing.xxs)
    }
}
