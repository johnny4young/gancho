import AppKit
import GanchoAI
import GanchoDesign
import GanchoKit
import SwiftUI

/// The contextual paywall: only ever AFTER the first successful paste-back
/// (gatekeeper rule), never as a gateway. No dark patterns — "Stay free"
/// is always visible and free really is forever.
struct PaywallView: View {
    @Environment(AppModel.self) private var model
    let trigger: PaywallGatekeeper.Trigger
    @Environment(\.dismiss) private var dismiss

    private let copy = PaywallCopy.standard
    @State private var licenseKey = ""
    @State private var licenseError: String?
    /// A second request would supersede the first and spend another seat.
    @State private var isSubmittingLicense = false
    /// Flips to the in-window "Welcome to Pro" celebration on a successful
    /// activation, instead of dismissing in silence — the success moment.
    @State private var didActivate = false

    var body: some View {
        Group {
            if didActivate {
                welcomeToPro
            } else {
                paywallBody
            }
        }
        .padding(GanchoTokens.Spacing.xl)
        .buttonStyle(GanchoButtonStyle(.secondary))
        .frame(width: 480)
        // Pin the height to the content's ideal. A fixed-width view with a
        // content-driven height inside a non-resizable NSWindow makes AppKit
        // loop its layout passes (the ">100 update passes" abort). Every other
        // hosted window pins both dimensions; this one only pinned width.
        .fixedSize(horizontal: false, vertical: true)
        // Without a container, the identifier replaces every child's own.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("paywall")
        .onAppear {
            // Funnel instrumentation, local counters (telemetry buckets
            // pick these up): paywall_shown by trigger.
            let key = "paywall-shown-\(trigger.rawValue)"
            model.defaults.set(model.defaults.integer(forKey: key) + 1, forKey: key)
        }
        #if !GANCHO_DIRECT_DOWNLOAD
            .onChange(of: model.tier) { _, newTier in
                if newTier == .pro { didActivate = true }
            }
        #endif
    }

    private var paywallBody: some View {
        VStack(spacing: GanchoTokens.Spacing.md) {
            Text(LocalizedStringKey(copy.headline))
                .panelFont(size: 27, design: .serif)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)

            HStack(alignment: .top, spacing: GanchoTokens.Spacing.lg) {
                column(title: "Free forever", points: copy.freeForeverPoints)
                column(title: "Pro", points: copy.proPoints)
            }

            if IntelligenceCapability.current() == .requiresMacOS26 {
                Text("Model-backed AI features require macOS 26.")
                    .panelFont(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("paywall-macos26-ai-note")
            }

            #if GANCHO_DIRECT_DOWNLOAD
                // A license that exists but hasn't been confirmed lately is not
                // a sales opportunity — this user already paid. Offer to check
                // again instead of asking them to buy what they own.
                if model.licenseEntitlement == .lapsed {
                    lapsedLicenseNotice
                } else {
                    earlyAdopterPricing
                    // Direct download: buy on Polar, then paste the key.
                    // The primary is Buy until a key is pasted, then Activate.
                    verbButton(
                        "Get Gancho Pro", systemImage: "cart.fill", identifier: "buy-pro",
                        isPrimary: !hasLicenseKey, runsOnReturn: returnBuys
                    ) {
                        NSWorkspace.shared.open(PolarStore.checkoutURL)
                    }
                    TextField("Paste your license key", text: $licenseKey)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("license-key-field")
                    if let licenseError {
                        Text(LocalizedStringKey(licenseError))
                            .panelFont(.footnote)
                            .foregroundStyle(GanchoTokens.Palette.danger)
                    }
                    verbButton(
                        "Activate", systemImage: "checkmark.seal.fill",
                        identifier: "activate-license", isPrimary: hasLicenseKey
                    ) {
                        Task { await activate() }
                    }
                    .disabled(!hasLicenseKey || isSubmittingLicense)
                }
            #else
                if model.purchases.isPurchaseAvailable {
                    // Gancho Pro is a single one-time purchase; the live price
                    // comes from StoreKit once the product resolves.
                    ForEach(ProCatalog.all) { product in
                        verbButton(
                            LocalizedStringKey("Upgrade — \(product.displayName)"),
                            systemImage: "star.fill",
                            identifier: "upgrade-\(product.plan.rawValue)",
                            isPrimary: product.id == ProCatalog.all.first?.id,
                            runsOnReturn: returnBuys
                        ) {
                            model.buyPlan(product.plan)
                            dismiss()
                        }
                    }
                    Button("Restore purchases") {
                        model.restorePurchases()
                    }
                    .accessibilityIdentifier("restore-button")
                } else {
                    Text("In-app purchases are unavailable on this device.")
                        .panelFont(.footnote)
                        .foregroundStyle(.secondary)
                }
            #endif

            Button("Stay free") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .ganchoButtonStyle(.tertiary)
                .accessibilityIdentifier("stay-free-button")
        }
    }

    /// A contextual paywall appears on its own, so a Return meant for the panel
    /// must not buy.
    private var returnBuys: Bool { trigger == .settingsPro }

    /// One filled verb per state; Return runs it unless `runsOnReturn` says no.
    private func verbButton(
        _ title: LocalizedStringKey, systemImage: String, identifier: String,
        isPrimary: Bool = true, runsOnReturn: Bool = true, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) { Label(title, systemImage: systemImage) }
            .keyboardShortcut(isPrimary && runsOnReturn ? KeyboardShortcut.defaultAction : nil)
            .ganchoButtonStyle(isPrimary ? .primary : .secondary)
            .accessibilityIdentifier(identifier)
    }

    #if GANCHO_DIRECT_DOWNLOAD
        private var hasLicenseKey: Bool {
            !licenseKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        private var earlyAdopterPricing: some View {
            let offerActive = EarlyAdopterOffer.isActive()
            return VStack(spacing: GanchoTokens.Spacing.xxs) {
                HStack(alignment: .firstTextBaseline, spacing: GanchoTokens.Spacing.xs) {
                    Text(verbatim: offerActive ? "$19.99" : "$25")
                        .panelFont(size: 22, .bold)
                        .monospacedDigit()
                    if offerActive {
                        Text(verbatim: "$25")
                            .panelFont(.title3)
                            .monospacedDigit()
                            .strikethrough()
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Regular price $25")
                        Text("Early Adopter")
                            .panelFont(.caption, .semibold)
                            .padding(.horizontal, GanchoTokens.Spacing.xs)
                            .padding(.vertical, GanchoTokens.Spacing.xxs)
                            .ganchoTintedPill(GanchoTokens.Palette.success, wash: 0.14)
                    }
                }
                Text("Perpetual Pro license + 1 year of included updates.")
                    .panelFont(.callout, .medium)
                    .multilineTextAlignment(.center)
                Text("Renewing after 12 months is optional; Pro and iCloud sync keep working.")
                    .panelFont(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if offerActive {
                    Text("Early Adopter price through March 15, 2027.")
                        .panelFont(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(GanchoTokens.Spacing.sm)
            .ganchoSurface()
            .accessibilityIdentifier("paywall-pricing")
        }

        /// Shown when a real license is on this Mac but Polar hasn't
        /// confirmed it inside the grace window. Nothing was lost — reconnecting
        /// restores Pro — so this explains rather than sells.
        @ViewBuilder private var lapsedLicenseNotice: some View {
            Label(
                "We haven’t been able to confirm your Pro license lately. Reconnect and check again to restore it.",
                systemImage: "wifi.exclamationmark"
            )
            .panelFont(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .accessibilityIdentifier("license-lapsed")
            if let licenseError {
                Text(LocalizedStringKey(licenseError))
                    .panelFont(.footnote)
                    .foregroundStyle(GanchoTokens.Palette.danger)
            }
            verbButton(
                "Check again", systemImage: "arrow.clockwise", identifier: "recheck-license"
            ) {
                Task {
                    guard !isSubmittingLicense else { return }
                    isSubmittingLicense = true
                    defer { isSubmittingLicense = false }
                    licenseError = nil
                    await model.recheckLicense()
                    switch model.licenseEntitlement {
                    case .pro:
                        NSAccessibility.post(
                            element: NSApp as Any, notification: .announcementRequested,
                            userInfo: [
                                .announcement: AppLanguage.localizedString(
                                    "Welcome to Pro. Everything is unlocked."),
                                .priority: NSAccessibilityPriorityLevel.high.rawValue
                            ])
                        didActivate = true
                    case .lapsed:
                        licenseError =
                            "Still couldn’t reach the license server. "
                            + "Check your connection and try again."
                    case .none:
                        licenseError =
                            "Your Pro license is no longer valid or was revoked. "
                            + "Enter a new key or purchase a license."
                    }
                }
            }
            .disabled(isSubmittingLicense)
        }

        /// Validates the pasted key and reports the *specific* reason it didn't
        /// take, instead of one flat "couldn't activate" — a wrong/used-up key, a
        /// network problem, or a build that can't license. On success it shows the
        /// "Welcome to Pro" moment rather than dismissing in silence.
        private func activate() async {
            guard !isSubmittingLicense else { return }
            isSubmittingLicense = true
            defer { isSubmittingLicense = false }
            let key = licenseKey.trimmingCharacters(in: .whitespacesAndNewlines)
            licenseError = nil
            switch await model.activateLicense(key) {
            case .activated:
                NSAccessibility.post(
                    element: NSApp as Any, notification: .announcementRequested,
                    userInfo: [
                        .announcement: AppLanguage.localizedString(
                            "Welcome to Pro. Everything is unlocked."),
                        .priority: NSAccessibilityPriorityLevel.high.rawValue
                    ])
                didActivate = true
            case .invalidKey:
                licenseError =
                    "That key isn’t valid, or it’s already been used up. Double-check the key from your purchase email."
            case .networkUnavailable:
                licenseError =
                    "Couldn’t reach the license server. Check your connection and try again."
            case .storageUnavailable:
                licenseError =
                    "Your key is valid, but the license couldn’t be saved on this Mac. "
                    + "Check Keychain access and try again."
            case .notLicensable:
                licenseError = "Purchases aren’t open in this build yet."
            }
        }
    #endif

    /// The in-window success moment after activation: a one-time celebration of
    /// what just unlocked, then an explicit Done (no silent dismiss).
    private var welcomeToPro: some View {
        VStack(spacing: GanchoTokens.Spacing.md) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 52))
                .foregroundStyle(GanchoTokens.Palette.ink2)
                .accessibilityHidden(true)
            Text("Welcome to Pro")
                .panelFont(size: 27, design: .serif)
                .accessibilityAddTraits(.isHeader)
            Text("Everything is unlocked. Thanks for backing Gancho.")
                .panelFont(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
                ForEach(copy.proPoints, id: \.self) { point in
                    Label(LocalizedStringKey(point), systemImage: "checkmark")
                        .panelFont(.callout)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(GanchoTokens.Spacing.sm)
            .ganchoSurface()
            verbButton("Done", systemImage: "checkmark", identifier: "welcome-done") {
                dismiss()
            }
        }
        .accessibilityIdentifier("welcome-to-pro")
    }

    private func column(title: LocalizedStringKey, points: [String]) -> some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
            Text(title).panelFont(.headline)
            ForEach(points, id: \.self) { point in
                Label {
                    Text(LocalizedStringKey(point))
                } icon: {
                    Image(systemName: "checkmark").foregroundStyle(GanchoTokens.Palette.ink2)
                }
                .panelFont(.callout)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(GanchoTokens.Spacing.sm)
        .ganchoSurface()
    }
}

@MainActor
final class PaywallWindowController {
    private var window: NSWindow?

    func show(trigger: PaywallGatekeeper.Trigger, model: AppModel) {
        guard
            PaywallGatekeeper.shouldShow(
                trigger: trigger, tier: model.tier,
                hasPastedBackOnce: model.defaults.object(forKey: "first-pasteback-at")
                    != nil)
        else { return }
        model.panel.hide()
        let hosting = NSHostingController(
            rootView: PaywallView(trigger: trigger).environment(model).ganchoTinted())
        let created = NSWindow(contentViewController: hosting)
        created.title = AppLanguage.localizedString("Gancho Pro")
        created.styleMask = [.titled, .closable]
        created.isReleasedWhenClosed = false
        created.collectionBehavior = [.moveToActiveSpace]
        created.sizeToFitContentAndCenter()
        window = created
        created.bringToFront()
    }
}
