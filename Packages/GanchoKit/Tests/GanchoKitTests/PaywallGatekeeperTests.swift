import StoreKit
import Testing

@testable import GanchoKit

@Suite("Paywall gating — value before paywall")
struct PaywallGatekeeperTests {
    @Test("Contextual triggers wait for the first paste-back")
    func contextualWaitsForValue() {
        #expect(
            !PaywallGatekeeper.shouldShow(
                trigger: .freeLimitReached, tier: .free, hasPastedBackOnce: false))
        #expect(
            PaywallGatekeeper.shouldShow(
                trigger: .freeLimitReached, tier: .free, hasPastedBackOnce: true))
        #expect(
            !PaywallGatekeeper.shouldShow(
                trigger: .proFeatureTouched, tier: .free, hasPastedBackOnce: false))
    }

    @Test("Settings Pro is user navigation — always allowed on free")
    func settingsAlwaysAllowed() {
        #expect(
            PaywallGatekeeper.shouldShow(
                trigger: .settingsPro, tier: .free, hasPastedBackOnce: false))
    }

    @Test("Pro users never see a paywall")
    func proNeverSees() {
        for trigger in PaywallGatekeeper.Trigger.allCases {
            #expect(
                !PaywallGatekeeper.shouldShow(
                    trigger: trigger, tier: .pro, hasPastedBackOnce: true))
        }
    }

    @Test("Standard Pro copy lists encrypted iCloud sync as a shipped benefit")
    func standardCopyIncludesSync() {
        let copy = PaywallCopy.standard

        #expect(copy.proPoints.contains("Unlimited history, pins, and boards"))
        #expect(copy.proPoints.contains("Encrypted iCloud sync"))
        // Sync ships now — the copy must not still hedge it as "coming soon".
        #expect(!copy.proPoints.contains { $0.localizedCaseInsensitiveContains("coming soon") })
    }

    @Test("Purchase feedback stays silent on entitled and cancelled outcomes")
    func purchaseFeedbackMessages() {
        #expect(StorePurchaseFeedback.message(for: PurchaseOutcome.entitled) == nil)
        #expect(StorePurchaseFeedback.message(for: PurchaseOutcome.cancelled) == nil)
        #expect(
            StorePurchaseFeedback.message(for: PurchaseOutcome.pending)
                == "Your purchase is waiting for approval.")
        #expect(
            StorePurchaseFeedback.message(for: PurchaseOutcome.failed)
                == "Couldn’t complete the purchase.")
    }

    @Test("Restore feedback distinguishes restored, empty, and failed without external steering")
    func restoreFeedbackMessages() {
        let messages = [
            RestoreOutcome.restored, .nothingToRestore, .failed
        ].map(StorePurchaseFeedback.message(for:))

        #expect(messages[0] == "Pro restored — enjoy.")
        #expect(messages[1] == "No purchase to restore on this Apple ID.")
        #expect(messages[2] == "Couldn’t restore purchases.")
        #expect(!messages.contains { $0?.localizedCaseInsensitiveContains("gancho.app") == true })
    }

    @Test("A dismissed App Store sign-in is a cancellation, not a failed restore")
    func cancelledRestoreStaysSilent() {
        let cancelled = RestoreOutcome(restoreError: StoreKitError.userCancelled)
        #expect(cancelled == .cancelled)
        #expect(StorePurchaseFeedback.message(for: cancelled) == nil)
        let offline = RestoreOutcome(restoreError: URLError(.notConnectedToInternet))
        #expect(offline == .failed)
    }
}
