import ClipboardCore

/// When a secret another app copied is cleared from the macOS clipboard.
public enum ExternalSecretAutoClearPolicy {
    /// The pasteboard change to clear later, or nil when this capture stays.
    public static func changeCountToClear(
        for capture: PasteboardCapture, requiresMasking: Bool, enabled: Bool
    ) -> Int? {
        guard enabled, requiresMasking, !capture.isFromUniversalClipboard else { return nil }
        return capture.change?.count
    }

    /// The clear comes a minute after the copy, so its toast must not show up on
    /// a shared screen or replace a toast whose button is still on offer.
    public static func shouldShowClearedToast(
        privateMode: Bool, sharingScreen: Bool, hasVisibleAction: Bool
    ) -> Bool {
        !privateMode && !sharingScreen && !hasVisibleAction
    }
}
