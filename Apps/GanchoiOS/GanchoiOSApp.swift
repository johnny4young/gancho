import ClipboardCore
import CoreSpotlight
import GanchoAI
import GanchoAppCore
import GanchoDesign
import GanchoKit
import GanchoTelemetry
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WidgetKit

/// iOS companion shell (pre-alpha). Proves the honest capture story end to
/// end: intent-based reads only (capture button, UIPasteControl, share
/// extension inbox), detect-before-read hints, and NO background polling —
/// the App Review notes promise exactly this behavior.
@main
struct GanchoiOSApp: App {
    // Registers the app with APNs at launch (see `GanchoiOSAppDelegate`):
    // CKSyncEngine only auto-fetches remote changes when the process holds a
    // push token, and a fresh install starts without one until it asks.
    @UIApplicationDelegateAdaptor(GanchoiOSAppDelegate.self) private var appDelegate
    @State private var model: IOSAppModel
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Large titles take the serif; the bar draws them, so UIKit sets it.
        if let serif = GanchoType.uiFont(.title, size: 40, textStyle: .largeTitle) {
            UINavigationBar.appearance().largeTitleTextAttributes = [.font: serif]
        }
        let model = IOSAppModel()
        _model = State(initialValue: model)
        // Expose the model's content-free diagnostics log to the app delegate,
        // so a push-registration failure lands in "Recent issues" like macOS.
        GanchoiOSRuntime.model = model
    }
    /// One-time welcome: iOS's intent-based capture is novel, so first launch
    /// explains the save paths before dropping the user on an empty list.
    @AppStorage("ios-has-seen-welcome") private var hasSeenWelcome = false
    /// UI-test hook: show the welcome once this launch, whatever the simulator's flag says.
    @State private var forcesWelcome = Self.launchForcesWelcome
    /// The clip a paste on the welcome saved, opened after the sheet closes.
    @State private var onboardingLanding: ClipItem?

    private static var launchForcesWelcome: Bool {
        #if DEBUG
            ProcessInfo.processInfo.arguments.contains("-open-welcome-on-launch")
        #else
            false
        #endif
    }

    /// UI-test hook: route straight to the Privacy Center on launch (no
    /// welcome, no navigation) so XCUITest can assert the diagnostics log.
    private var routeToPrivacyCenter: Bool {
        ProcessInfo.processInfo.arguments.contains("-open-privacy-center-on-launch")
    }

    /// UI-test hook: land directly on the capture UI without mutating the user's
    /// first-run flag. Capture-flow tests should not depend on simulator defaults.
    private var skipWelcomeOnLaunch: Bool {
        ProcessInfo.processInfo.arguments.contains("-skip-welcome-on-launch")
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if routeToPrivacyCenter {
                    NavigationStack { IOSPrivacyCenterView() }
                } else if UIDevice.current.userInterfaceIdiom == .pad {
                    // iPad gets the sidebar layout; iPhone keeps the stack.
                    IPadSplitView()
                } else {
                    CaptureView()
                }
            }
            .environment(model)
            .alert(
                "Help improve Gancho?",
                isPresented: Binding(
                    get: { model.isTelemetryConsentPromptPresented },
                    set: { model.isTelemetryConsentPromptPresented = $0 })
            ) {
                Button("Allow anonymous diagnostics") {
                    model.setTelemetryConsent(.enabled)
                }
                Button("Keep disabled", role: .cancel) {
                    model.setTelemetryConsent(.disabled)
                }
            } message: {
                Text(
                    // swiftlint:disable:next line_length
                    "Gancho can share anonymous feature counts and broad performance buckets. It never sends clipboard content, titles, searches, or source-app names."
                )
            }
            .modifier(SyncOptInAlert(model: model))
            // Post-launch maintenance: the cosmetic legacy-preview backfill
            // moved off the synchronous store open (it scanned image rows on
            // every cold launch); run it once the first frame is up. The
            // Spotlight reconcile follows: it repairs any curation change the
            // app missed and applies the toggle state.
            .task {
                guard let full = model.full else { return }
                try? await full.backfillLegacyPreviews()
                model.refreshSpotlight()
            }
            // A curated snippet opened from Spotlight lands on its detail via
            // the same deep link the widgets use.
            .onContinueUserActivity(CSSearchableItemActionType) { activity in
                guard
                    let identifier = activity.userInfo?[CSSearchableItemActivityIdentifier]
                        as? String,
                    let url = URL(string: "gancho://clip/\(identifier)")
                else { return }
                model.handleDeepLink(url)
            }
            // An embedding-model bump leaves old vectors behind; re-embed them
            // in the background (no-op while the pipeline version is
            // unchanged). Cancelled with the scene — progress lives in the
            // rows, so the next launch resumes where this one stopped.
            .task(priority: .utility) {
                guard model.intelligence.semanticSearch,
                    let source = model.full as? any EmbeddingBackfillSource
                else { return }
                await EmbeddingRefreshService().run(store: source)
            }
            // Clips synced from another device arrive without a vector; embedding
            // is Pro, as it is at capture. Restarts (and so stops) whenever the
            // tier or the toggle changes.
            .task(
                id: BackfillGate(tier: model.tier, on: model.intelligence.semanticSearch),
                priority: .utility
            ) {
                guard model.tier == .pro, model.intelligence.semanticSearch,
                    let source = model.full as? any EmbeddingBackfillSource
                else { return }
                await EmbeddingRefreshService().backfill(store: source)
            }
            // Widget deep links (`gancho://clip/<id>`) open the right clip.
            .onOpenURL { model.handleDeepLink($0) }
            .ganchoTinted()
            .sheet(
                isPresented: Binding(
                    get: {
                        (!hasSeenWelcome || forcesWelcome) && !routeToPrivacyCenter
                            && !skipWelcomeOnLaunch
                    },
                    set: { showing in
                        if !showing {
                            hasSeenWelcome = true
                            forcesWelcome = false
                        }
                    }),
                onDismiss: {
                    // Opened only once the welcome is gone: one sheet at a time.
                    if let onboardingLanding { model.deepLinkClip = onboardingLanding }
                    onboardingLanding = nil
                },
                content: {
                    IOSOnboardingView(
                        onDone: {
                            model.completeOnboarding()
                            hasSeenWelcome = true
                            forcesWelcome = false
                        },
                        onSaved: { clip in
                            // A save that lands after a swipe-down has no dismissal left to open it.
                            if !hasSeenWelcome || forcesWelcome { onboardingLanding = clip }
                        }
                    )
                    .environment(model)
                    .ganchoTinted()
                })
        }
        .onChange(of: scenePhase) { _, phase in
            // Release the encrypted store's SQLite locks before iOS suspends the
            // process (avoids 0xDEAD10CC), and resume on return to foreground.
            switch phase {
            case .background:
                // Purge on the way out — the moment the user leaves is when
                // "sensitive expires in minutes" starts to matter — but NEVER
                // at the cost of the 0xDEAD10CC guard. The assertion below
                // buys the time, and `suspend()` runs on both exits: when the
                // purge finishes, and when iOS takes the time back.
                BackgroundPurge.run(model: model)
                RetentionBackgroundTask.schedule()
            case .active:
                StoreSuspension.appDidBecomeActive()
                // With the store resumed, run the retention/tier pass the Mac
                // does on a timer — iOS gets it on return to foreground,
                // throttled inside runMaintenance() so frequent app switches
                // don't repeat the full purge + blob sweep.
                Task { await model.runMaintenance() }
            default: break
            }
        }
    }
}

/// Weak handle to the live model so the UIKit app delegate — which SwiftUI
/// constructs separately from the `@State` model — can reach its content-free
/// diagnostics log. Mirrors macOS's `GanchoRuntime.model`.
@MainActor
enum GanchoiOSRuntime {
    static weak var model: IOSAppModel?
}

/// Registers the app with APNs at launch. CKSyncEngine subscribes to and
/// consumes CloudKit's change pushes itself, but only once the process holds a
/// device token — which a window app requests here (a fresh install has none,
/// so inbound sync goes quiet until it asks). The success callback is a no-op
/// (the app only needs to BE registered, not to forward the payload); the
/// failure callback logs content-free so a lost subscription is diagnosable.
final class GanchoiOSAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        application.registerForRemoteNotifications()
        // Registration must happen before launch completes, so it lives here
        // rather than in a scene callback.
        RetentionBackgroundTask.register { GanchoiOSRuntime.model }
        return true
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {}

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        Task { @MainActor in
            GanchoiOSRuntime.model?.diagnostics.record(
                String(localized: "Sync"),
                String(
                    localized:
                        "Couldn’t subscribe to iCloud change notifications; inbound sync may lag."))
        }
    }
}

/// What the background embedding backfill depends on.
private struct BackfillGate: Hashable {
    let tier: UserTier
    let on: Bool
}
