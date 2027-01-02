import GanchoDesign
import SwiftUI

/// Offers to take back the delete that just hid one or more clips, for as
/// long as the model can still undo it.
struct DeletionUndoBanner: View {
    let count: Int
    let onUndo: () -> Void

    var body: some View {
        HStack(spacing: GanchoTokens.Spacing.sm) {
            Image(systemName: "trash")
                .foregroundStyle(GanchoTokens.Palette.ink2)
                .accessibilityHidden(true)
            message
                .font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("deletion-undo-message")
            Button("Undo", action: onUndo)
                .ganchoButtonStyle(.primary)
                .controlSize(.small)
                .frame(minHeight: GanchoTokens.HitTarget.touch)
                .accessibilityIdentifier("deletion-undo-action")
        }
        .captureBanner()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("deletion-undo")
    }

    @ViewBuilder private var message: some View {
        if count == 1 {
            Text("Clip deleted")
        } else {
            Text("\(count) clips deleted")
        }
    }
}

/// Reserves the banner's space inside the history column, like the reuse
/// suggestion's inset; applied after it, so Undo sits nearest the thumb.
private struct DeletionUndoInset: ViewModifier {
    @Environment(IOSAppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let deletion = model.undoableDeletion {
                    DeletionUndoBanner(count: deletion.clipIDs.count) { model.undoDeletion() }
                        .transition(
                            GanchoMotion.travel(
                                .move(edge: .bottom).combined(with: .opacity),
                                reduceMotion: reduceMotion))
                }
            }
            .animation(
                GanchoMotion.smooth(reduceMotion: reduceMotion), value: model.undoableDeletion)
    }
}

extension View {
    func deletionUndoInset() -> some View { modifier(DeletionUndoInset()) }
}
