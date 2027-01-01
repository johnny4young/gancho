import ClipboardCore
import GanchoKit

/// When a secret another app copied is cleared from the macOS clipboard.
public enum ExternalSecretAutoClearPolicy {
    /// The pasteboard change to clear later, or nil when this capture stays.
    public static func changeCountToClear(
        for item: ClipItem, capture: PasteboardCapture, enabled: Bool
    ) -> Int? {
        guard enabled, !capture.isFromUniversalClipboard,
            ClipSafePresentation.requiresMasking(item)
        else { return nil }
        return capture.change?.count
    }

    /// The clear comes a minute after the copy, so its toast must not show up on
    /// a shared screen or replace an Undo still on offer.
    public static func shouldShowClearedToast(
        privateMode: Bool, sharingScreen: Bool, hasVisibleUndo: Bool
    ) -> Bool {
        !privateMode && !sharingScreen && !hasVisibleUndo
    }
}
