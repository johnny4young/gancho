import ClipboardCore
import Foundation
import Testing

@testable import GanchoAppCore

@Suite("External secret auto-clear policy")
struct ExternalSecretAutoClearPolicyTests {
    private func capture(
        changeCount: Int? = 42,
        isFromUniversalClipboard: Bool = false
    ) -> PasteboardCapture {
        PasteboardCapture(
            payload: .text("synthetic"),
            isFromUniversalClipboard: isFromUniversalClipboard,
            change: changeCount.map { .init(count: $0, observedAt: Date(timeIntervalSince1970: 0)) }
        )
    }

    @Test("Only a masked copy made on this Mac is timed, and only while enabled")
    func changeCountToClear() {
        func change(
            _ capture: PasteboardCapture, requiresMasking: Bool = true, enabled: Bool = true
        ) -> Int? {
            ExternalSecretAutoClearPolicy.changeCountToClear(
                for: capture, requiresMasking: requiresMasking, enabled: enabled)
        }
        #expect(change(capture()) == 42)
        #expect(change(capture(), enabled: false) == nil)
        #expect(change(capture(), requiresMasking: false) == nil)
        #expect(change(capture(isFromUniversalClipboard: true)) == nil)
        #expect(change(capture(changeCount: nil)) == nil)
    }

    @Test("Toast shows only outside Private Mode, screen sharing, and a toast with a button")
    func toastGating() {
        #expect(
            ExternalSecretAutoClearPolicy.shouldShowClearedToast(
                privateMode: false, sharingScreen: false, hasVisibleAction: false))
        #expect(
            !ExternalSecretAutoClearPolicy.shouldShowClearedToast(
                privateMode: true, sharingScreen: false, hasVisibleAction: false))
        #expect(
            !ExternalSecretAutoClearPolicy.shouldShowClearedToast(
                privateMode: false, sharingScreen: true, hasVisibleAction: false))
        #expect(
            !ExternalSecretAutoClearPolicy.shouldShowClearedToast(
                privateMode: false, sharingScreen: false, hasVisibleAction: true))
    }
}
