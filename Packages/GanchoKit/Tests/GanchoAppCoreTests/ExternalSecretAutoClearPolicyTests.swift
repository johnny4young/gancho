import ClipboardCore
import Foundation
import GanchoKit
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

    @Test("Schedules for masked kinds and sensitive items when enabled and local")
    func schedulesForMaskedLocalCaptures() {
        for (kind, isSensitive) in [
            (ClipContentKind.secret, false),
            (ClipContentKind.creditCard, false),
            (ClipContentKind.jwt, false),
            (ClipContentKind.text, true)
        ] {
            let item = ClipItem(kind: kind, contentHash: "h", isSensitive: isSensitive)
            #expect(
                ExternalSecretAutoClearPolicy.changeCountToClear(
                    for: item, capture: capture(changeCount: 77), enabled: true) == 77)
        }
    }

    @Test("Skips when disabled, remote, missing changeCount, or non-masked")
    func skipsIneligibleCaptures() {
        let secret = ClipItem(kind: .secret, contentHash: "h", isSensitive: true)
        #expect(
            ExternalSecretAutoClearPolicy.changeCountToClear(
                for: secret, capture: capture(), enabled: false) == nil)
        #expect(
            ExternalSecretAutoClearPolicy.changeCountToClear(
                for: secret, capture: capture(isFromUniversalClipboard: true), enabled: true) == nil
        )
        #expect(
            ExternalSecretAutoClearPolicy.changeCountToClear(
                for: secret, capture: capture(changeCount: nil), enabled: true) == nil)
        for kind in [ClipContentKind.text, ClipContentKind.url] {
            let plain = ClipItem(kind: kind, contentHash: "h", isSensitive: false)
            #expect(
                ExternalSecretAutoClearPolicy.changeCountToClear(
                    for: plain, capture: capture(), enabled: true) == nil)
        }
    }

    @Test("Toast shows only outside Private Mode, screen sharing, and Delete Undo")
    func toastGating() {
        #expect(
            ExternalSecretAutoClearPolicy.shouldShowClearedToast(
                privateMode: false, sharingScreen: false, hasVisibleUndo: false))
        #expect(
            !ExternalSecretAutoClearPolicy.shouldShowClearedToast(
                privateMode: true, sharingScreen: false, hasVisibleUndo: false))
        #expect(
            !ExternalSecretAutoClearPolicy.shouldShowClearedToast(
                privateMode: false, sharingScreen: true, hasVisibleUndo: false))
        #expect(
            !ExternalSecretAutoClearPolicy.shouldShowClearedToast(
                privateMode: false, sharingScreen: false, hasVisibleUndo: true))
    }
}
