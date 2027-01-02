import UIKit

/// The app's haptic vocabulary: one cue per outcome, so the same result feels
/// the same from every screen.
enum Haptic {
    /// Something landed: a copy, a save.
    case success
    /// A free-tier or size limit stopped the action.
    case limit
    case failure
    /// A state flipped in place: a pin, a picked board.
    case toggle
    /// A clip left the list while Undo can still bring it back.
    case removal
    case restore

    func play() {
        switch self {
        case .success: UINotificationFeedbackGenerator().notificationOccurred(.success)
        case .limit: UINotificationFeedbackGenerator().notificationOccurred(.warning)
        case .failure: UINotificationFeedbackGenerator().notificationOccurred(.error)
        case .toggle: UISelectionFeedbackGenerator().selectionChanged()
        case .removal: UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        case .restore: UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }
}

extension CaptureStatusNote.Kind {
    var haptic: Haptic {
        switch self {
        case .success: .success
        case .limit: .limit
        case .failure: .failure
        }
    }
}
