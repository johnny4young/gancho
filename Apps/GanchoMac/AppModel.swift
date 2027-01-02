import AppIntents
import AppKit
import ApplicationServices
import ClipboardCore
import GanchoAI
import GanchoAppCore
import GanchoDesign
import GanchoKit
import GanchoSync
import KeyboardShortcuts
import SwiftUI

// AppModel is the macOS composition root; extracting startup wiring is a
// behavior-sensitive refactor, so keep this file-length exception local.
// swiftlint:disable file_length

#if DEBUG
    /// Test-only policy for deterministic UI tests on machines where macOS pasteboard
    /// privacy is set to Ask or Deny. Opted in by launch argument only.
    private struct UITestAllowedPasteboardAccessPolicy: PasteboardAccessPolicy {
        func currentVerdict() -> PasteboardAccessVerdict { .allowed }
    }

    /// UI-test paste sink: writes nothing, so a paste flow can run on a
    /// developer's desktop without replacing their clipboard. Opted in by launch
    /// argument only (see `AppModel.makePasteBackService`).
    private struct UITestDiscardingPasteboardWriter: PasteboardWriting {
        var changeCount: Int { 0 }
        func write(_ content: ClipContent, asPlainText: Bool, policy: PasteboardWritePolicy) -> Int
        { 0 }
        func currentText() -> String? { nil }
        @discardableResult
        func clear(ifUnchangedSince changeCount: Int) -> Bool { false }
    }

    /// UI-test paste sink: posts no ⌘V, so a test can never type into another app.
    private struct UITestDiscardingKeyEventPoster: KeyEventPosting {
        func postCommandKey(keyCode: CGKeyCode) {}
        func postKey(keyCode: CGKeyCode) {}
    }
#endif

/// The app's appearance override — Auto follows the system, Light/Dark force
/// it. Mirrors the design's Auto/Light/Dark control.
enum AppearancePreference: String, CaseIterable {
    case auto
    case light
    case dark

    /// The app-wide AppKit appearance to apply (nil = follow the system).
    var nsAppearance: NSAppearance? {
        switch self {
        case .auto: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

// The composition root owns monitor, persistence, sync, and release/license
// wiring. Split responsibilities in dedicated PRs rather than hiding this with
// a baseline.
// swiftlint:disable type_body_length
/// Central app state: wires monitor → classifier → GRDB store, owns the
/// paste-back service, preferences, retention, and the panel lifecycle.
@Observable
@MainActor
final class AppModel {
    // swiftlint:enable type_body_length
    /// Shared reuse-session owner; views continue to consume this model's
    /// facade properties and commands rather than reaching through directly.
    let reuseController: ReuseController
    /// Deletes inside their undo window: still stored, held out of the lists.
    let deletions: DeletionCoordinator
    /// The latest "Deleted" toast and the clips its Undo brings back.
    @ObservationIgnored private var undoToast: (clipIDs: [UUID], toast: Int)?
    var recentItems: [ClipItem] { reuseController.recentItems }
    /// Clips inside an undo window. The panel watches this to reconcile its
    /// cached list on the delete AND on the undo; `recentItems` only moves on
    /// the delete.
    var pendingDeletionIDs: Set<UUID> { reuseController.pendingDeletionIDs }
    /// True when the durable store failed to open and the app is running on the
    /// in-memory fallback — history won't survive a relaunch, so the panel warns.
    var storageIsEphemeral: Bool { !store.isDurable }

    /// Durable store under Application Support; falls back to in-memory if
    /// the disk store cannot open (never block launch on a storage error).
    let store: any ClipboardStore
    /// Atomic migration surface over the same concrete store. Kept separate
    /// from `ClipboardStore` so test doubles and ordinary clients do not gain
    /// import-only responsibilities.
    let migrationStore: any ClipImporting
    /// Full first-party store surface, downcast once from `store`; nil on the
    /// in-memory fallback. Feature code (this model and the views) reaches every
    /// capability through it instead of downcasting to the concrete class.
    ///
    /// Named for the facet, NOT the implementation, and deliberately so: this
    /// was `grdbStore`, which read as a concrete `GRDBClipboardStore` handle
    /// and sent readers looking for GRDB APIs that are not on it. The concrete
    /// handle is the next property, and it says so.
    let fullStore: (any FullClipStore)?
    var textReuseReader: (any ClipReading)? { fullStore }
    var storedImageTextReader: (any StoredImageTextReading)? {
        fullStore as? any StoredImageTextReading
    }
    var reviewedImageStore: (any ReviewedImageStoring)? { fullStore as? any ReviewedImageStoring }
    var textRecipeStore: (any TextRecipeStoring)? { fullStore }
    /// Narrow concrete handle kept ONLY to construct in-module engines
    /// (`RetentionEngine`, `TierEnforcement`, `GanchoArchive`), to feed
    /// `SyncEngineFactory`, and to reach the MCP access log / sync-internal
    /// tombstone list — none of which belong in a client facet.
    let grdbForEngines: GRDBClipboardStore?
    /// Cached image thumbnails for the history rows and the peek.
    let thumbnails: ClipThumbnailStore
    let libraryThumbnails: GanchoDesign.ClipThumbnailStore

    let monitor: MacPasteboardMonitor
    private let captureLifecycle: CaptureLifecycleController
    private var pausedForMenuBarUnavailable = false
    var monitorStatus: MonitorStatus { captureLifecycle.status }
    var ignoresNextCopy: Bool { captureLifecycle.ignoresNextCopy }
    /// The app sharing the screen while capture is paused for it.
    var sharingAppName: String? { captureLifecycle.sharingAppName }
    var screenShareSession: Int { captureLifecycle.screenShareSession }
    /// The share whose previews the user chose to show anyway.
    var revealedScreenShareSession: Int?
    /// Visible clips for the menu-bar header; the count query is async.
    var menuBarClipCount: Int?
    @ObservationIgnored private(set) lazy var copier = makeCopier()
    @ObservationIgnored private(set) lazy var pasteBack = makePasteBackService()
    @ObservationIgnored let clipboardPastes = ClipboardPasteGate()
    let privacyEvents = InMemoryPrivacyEventRecorder()
    /// Content-free log of recent operational issues (storage that wouldn't
    /// open, a sync that failed) for the Privacy Center and support — never any
    /// clip text, never persisted or uploaded.
    let diagnostics = DiagnosticLog()
    let panel: PanelController
    let quickPaste: QuickPasteController
    let detachedPeekWindows: DetachedPeekWindowController
    /// Transient HUD for action feedback (copy-only paste, pin/unpin).
    let toasts: ToastPresenter
    let copyHUD: CopyHUDPresenter
    let notchShelf = NotchShelfController()
    /// The menu-bar dot after an agent read, until it fades or the menu opens.
    var agentReadDotVisible = false
    /// Bumped when new ledger rows arrive, so an open ledger re-reads at once.
    var mcpLedgerRevision = 0
    /// "Show a menu-bar dot when an agent reads"; on unless turned off.
    var showsAgentReads = true {
        didSet {
            defaults.set(showsAgentReads, forKey: Self.showsAgentReadsKey)
            if !showsAgentReads { agentReadDotVisible = false }
        }
    }
    @ObservationIgnored var agentReadFeed: AgentReadFeed?
    @ObservationIgnored var agentReadFetch: Task<Void, Never>?
    @ObservationIgnored var agentReadFetchPending = false
    @ObservationIgnored var agentReadDotFade: Task<Void, Never>?
    let manualOCR: ManualOCRSession
    let manualOCRWindow = ManualOCRWindowController()
    let screenTextWorkflow: ScreenTextWorkflow
    /// Content-free store-mutation fan-out. Mutation sites post here instead of
    /// each remembering to call every reconciler; the `SpotlightCoordinator`
    /// subscribes and rebuilds the curated Spotlight set once per burst. This
    /// closes the "forgot to refresh X" class of bug (the two Spotlight-
    /// staleness blockers were exactly that).
    let storeChanges = StoreChangeBus()
    /// Owns the curated-Spotlight reconcile (bus subscription + debounce + the
    /// single donate/wipe worker). Reads the store and toggle at reconcile
    /// time, so it always donates the current curated set. Built and retained in
    /// `init` (not an inline property initializer: its `@MainActor` reconcile
    /// closures can only be formed inside an isolated body, never a default-
    /// argument context). `@ObservationIgnored` — it is infrastructure, never
    /// observed.
    @ObservationIgnored private var spotlightCoordinator: SpotlightCoordinator?
    private let spotlight = LibrarySpotlightService(index: CoreSpotlightIndexer())
    let welcomeWindow = WelcomeWindowController()
    let privacyCenterWindow = PrivacyCenterWindowController()
    let paywallWindow = PaywallWindowController()
    let permissionWindow = PasteboardPermissionWindowController()
    let libraryWindow = LibraryWindowController()
    @ObservationIgnored lazy var libraryClips = LibraryClipListModel(
        fetch: { [weak self] request, offset, limit in
            guard let self else { throw CancellationError() }
            return try await fetchLibraryClips(request, offset: offset, limit: limit)
        },
        count: { [weak self] request in
            guard let self else { throw CancellationError() }
            return try await countLibraryClips(request)
        })
    let savedFilters: SavedFiltersController
    let settingsWindow = SettingsWindowController()
    let backupRestore = BackupRestoreSession()
    let archiveMerge = BackupRestoreSession()
    let restoreQueue = RestoreQueue()
    let mcpAccessWindow = MCPAccessWindowController()
    let intelligenceWindow = IntelligenceWindowController()
    let purchases: any PurchaseHandling = AppModel.makePurchaseHandler()
    #if GANCHO_DIRECT_DOWNLOAD
        // Sparkle auto-updater, started at launch (direct-download channel only).
        let updater = SparkleUpdater()
    #endif

    /// Encrypted iCloud sync, behind the boundary. Owns the engine lifecycle
    /// (make/start/stop/reset + the enabled flag); this model keeps only the
    /// status state below and its UI mapping. A `NoopSyncEngine` until the user
    /// is Pro on an iCloud-signed-in device and turned sync on; `configureSync()`
    /// swaps in the real adapter and back as any of those changes.
    let syncController: SyncController

    /// This Mac's answer to "sync with iCloud?"; `setSyncOptIn` changes it.
    var syncOptIn: SyncOptIn
    var isSyncOptInPromptPresented = false

    /// Current sync state for the UI (panel indicator + Privacy Center).
    private(set) var syncStatus: SyncStatus = .idle

    /// Local MCP server opt-in + per-client grants, persisted beside the store
    /// so the `gancho` CLI and app resolve the same live authorization state.
    private(set) var mcpConfig: MCPServerConfig = .init()
    let mcpConfigDirectory: URL
    let isProductionStoreLaunch: Bool
    @ObservationIgnored var storeKeyBroker: StoreKeyBrokerServer?
    /// Archived `.unreadable-*` stores readable with a current Keychain key.
    var recoverableArchives: [RecoverableStoreArchive] = []
    /// Superseded `.replaced-by-restore-*` backups available for Undo.
    var replacedArchives: [RecoverableStoreArchive] = []
    /// Total clip rows (including Free-tier archived rows) for Replace/Undo alerts.
    /// Nil when the history on disk can't be read; nothing can merge into it then.
    var currentClipCountForPrivacy: Int?
    /// Set once the user schedules an archive restore for the next launch.
    var pendingArchiveRestore = false
    /// A restore started and could not finish; a relaunch retries it, undo rolls it back.
    var interruptedArchiveRestore = false
    @ObservationIgnored var lastReportedInterruptedArchiveRestore = false
    @ObservationIgnored var lastReportedPendingArchiveRestore = false
    /// Archived, replaced and set-aside store folders the Privacy Center can delete.
    var archivedCopies = ArchivedCopies.none
    @ObservationIgnored var archiveRefreshGeneration = 0
    /// One archive action (schedule, undo, cancel, delete) at a time, across
    /// every Privacy Center window this process opens.
    var archiveActionInFlight = false
    @ObservationIgnored var quickOpenGuard = QuickOpenGuard()

    /// Entitlement — StoreKit is the source of truth; the persisted value is
    /// only the cached default used until StoreKit answers on launch.
    var tier: UserTier {
        didSet { tier.save(to: defaults) }
    }
    /// Bumped by every applied tier, so a slow launch lookup cannot overwrite a
    /// tier StoreKit delivered while it was in flight.
    @ObservationIgnored private var tierGeneration = 0
    @ObservationIgnored private var stackIdleTask: Task<Void, Never>?
    @ObservationIgnored private let stackStrip = PasteStackRunStripController()
    @ObservationIgnored var registeredRecipeShortcuts: Set<UUID> = []
    @ObservationIgnored let releaseShortcuts = ReleaseShortcuts()

    private let curationController = ClipCurationController()
    private let deletionWorkflow = ClipDeletionWorkflow()
    private let editingController = ClipEditingController()
    struct PendingNotSecret: Identifiable, Equatable {
        let id = UUID()
        let item: ClipItem
        let summaries: [ClipSecretDemotionController.FindingSummary]
        let contentHash: String
    }

    private let secretDemotionController = ClipSecretDemotionController()
    /// Pending "Not a secret" confirmation (single-finding dialog or multi-finding sheet).
    var pendingNotSecret: PendingNotSecret?
    /// Incremented whenever `intelligence.secretDetection` changes so peek captions refresh.
    var secretPolicyRevision = 0
    @ObservationIgnored private var notSecretRequestToken = UUID()
    let ingestionCoordinator = ClipIngestionCoordinator()
    private let enrichmentScheduler = EnrichmentScheduler()
    let defaults: UserDefaults
    private var retentionTimer: Timer?
    /// Light periodic sync pull for the menu-bar agent (see `scheduleSyncPoll`).
    private var syncPollTimer: Timer?
    /// A deliberate user gesture supersedes delayed test-launch presentation.
    var uiTestLaunchPresentationIsSuppressed = false
    var uiTestPanelHasOpened = false
    @ObservationIgnored private var uiTestSeedTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var hasPresentedLaunchWindows = false
    var hasSeenWelcome: Bool { defaults.bool(forKey: "has-seen-welcome") }
    /// Wake-from-sleep sync catch-up (see the `didWakeNotification` observer).
    private var wakeObserver: NSObjectProtocol?

    /// Free AI-title "taste": how many of `FreeTierLimits.freeAITitleTaste` have
    /// been spent, and the consume step. Persisted so the budget survives relaunch.
    private var freeAITitlesUsed: Int { defaults.integer(forKey: "free-ai-titles-used") }
    private var freeAITitlesRemaining: Int {
        FreeTierLimits.freeAITitlesRemaining(used: freeAITitlesUsed)
    }
    private func consumeFreeAITitle() {
        defaults.set(freeAITitlesUsed + 1, forKey: "free-ai-titles-used")
    }

    /// Opt-out for the share auto-pause (on by default).
    var autoPauseOnScreenShare: Bool {
        get { captureLifecycle.autoPauseOnScreenShare }
        set { captureLifecycle.autoPauseOnScreenShare = newValue }
    }

    /// Remember successful searches for ⌘↑ recall (on by default). Queries can
    /// be as sensitive as clip content, so turning this OFF also erases the
    /// stored history immediately — a privacy toggle, not just a feature flag.
    var rememberSearches: Bool {
        get { reuseController.rememberSearches }
        set { reuseController.rememberSearches = newValue }
    }

    /// The panel's live query, mirrored by `PanelView.onChange` — so `paste`
    /// knows a search led to this paste and can remember the query. Cleared
    /// after recording: one remembered use per typed search.
    var activePanelQuery: String {
        get { reuseController.activeSearchQuery }
        set { reuseController.activeSearchQuery = newValue }
    }

    var preferences: CapturePreferences {
        get { captureLifecycle.preferences }
        set {
            let shelfChanged = newValue.notchShelf != captureLifecycle.preferences.notchShelf
            captureLifecycle.preferences = newValue
            if newValue.isPrivateModePaused { copyMerger.reset() }
            if shelfChanged { notchShelf.setEnabled(newValue.notchShelf) }
            if !newValue.autoClearExternalSecrets { copier.cancelExternalSecretClear() }
        }
    }

    @ObservationIgnored private var secretExceptionKeyLoad: SecretExceptionKeyStore.KeyLoad

    /// On-device intelligence toggles (the Intelligence screen). Each gates a
    /// real enrichment stage in `enrich`/`ClipItemFactory.make`.
    var intelligence: IntelligencePreferences {
        didSet {
            intelligence.save(to: defaults)
            if intelligence.upNext != oldValue.upNext { upNextPreferenceChanged() }
            if intelligence.secretDetection != oldValue.secretDetection {
                secretPolicyRevision += 1
            }
        }
    }

    @ObservationIgnored var copyMerger = DoubleCopyMerger()
    @ObservationIgnored let captureSaves: CaptureSaveQueue

    /// The panel's Up next slot; nil hides it.
    var upNextSlot: UpNextSlot?
    @ObservationIgnored var upNextRefresh: Task<Void, Never>?
    /// Paste-log writes and erases run in the order they were asked for.
    @ObservationIgnored let upNextWrites = OrderedWrites()

    /// How long a new Private Mode lasts before capture resumes by itself.
    var privateModeAutoOff: PrivateModeAutoOff {
        didSet {
            defaults.set(privateModeAutoOff.rawValue, forKey: PrivateModeAutoOff.defaultsKey)
            captureLifecycle.privateModeDurationChanged()
        }
    }

    /// Curated-Library Spotlight donation (snippets + pins only — never raw
    /// history). Turning it off wipes Gancho's Spotlight domain immediately.
    var spotlightIndexing: Bool {
        didSet {
            defaults.set(spotlightIndexing, forKey: "spotlightIndexing")
            notifyStoreChanged()
        }
    }

    var retentionPolicy: RetentionPolicy {
        didSet {
            retentionPolicy.save(
                to: defaults, preservingAutoAssignedGlobalFrom: oldValue)
        }
    }

    /// App appearance: Auto follows the system, Light/Dark force it.
    var appearance: AppearancePreference {
        didSet {
            defaults.set(appearance.rawValue, forKey: "appearance")
            applyAppearance()
        }
    }

    /// CloudKit stays at the platform composition root; GanchoAppCore receives
    /// only this transport-neutral factory closure.
    private static let syncEngineFactory: SyncController.EngineFactory = {
        store, tier, iCloud, entitled, state, onStatus, diagnostics, pollState in
        SyncEngineFactory.make(
            store: store,
            tier: tier,
            iCloudAvailable: iCloud,
            hasCloudKitEntitlement: entitled,
            stateStore: state,
            onStatus: onStatus,
            diagnostics: diagnostics,
            pollStateStore: pollState)
    }

    // Startup wires storage, capture policy, sync, licensing, and UI test hooks
    // in the same order as production launch; keep the exception local until a
    // dedicated composition-root split lands.
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    init() {
        // Launch → durable store ready (the panel's first usable moment).
        let launchInterval = Signpost.launchToStoreReady.begin()
        let appDefaults = Self.defaultsForLaunch()
        // One-way migration from versions that allowed a Dock override. Gancho
        // is now permanently menu-bar-only, so an existing `true` must not
        // survive as latent configuration or reappear in an exported snapshot.
        appDefaults.removeObject(forKey: "show-in-dock")
        LegacyAnalyticsCleanup.run(defaults: appDefaults)
        PanelTextSize.migrateLegacyLarge(in: appDefaults)
        defaults = appDefaults
        panel = PanelController(defaults: appDefaults)
        quickPaste = QuickPasteController(defaults: appDefaults)
        detachedPeekWindows = DetachedPeekWindowController(defaults: appDefaults)
        let directory = SharedStorageLocation.macAppStoreDirectory
        // Which store this launch wants, and opening it, both live in
        // `StoreBootstrap` — including the two UI-test hooks (a throwaway
        // durable store, and the forced in-memory fallback that makes the
        // "history isn't being saved" warning drivable). The throwaway store is
        // encrypted here so the Mac UI tests exercise the real open path.
        let storeRequest = StoreBootstrap.request()
        // Decide fresh-install vs existing-store retention BEFORE opening the
        // store, which creates `gancho.sqlite` on a fresh launch. Test launches
        // never write it.
        let launchRetention =
            storeRequest == .production
            ? RetentionPolicy.bootstrapIfNeeded(in: appDefaults, storeDirectory: directory)
            : RetentionPolicy.load(from: appDefaults)
        let opened = StoreBootstrap.open(
            storeRequest,
            configuration: StoreBootstrap.Configuration(
                productionDirectory: { directory },
                throwawayIsEncrypted: true,
                throwawayDirectoryPrefix: "gancho-uitest-store"))
        let grdb = opened.durable
        // MCP config follows the store: into the throwaway directory for a UI
        // test, into a scratch directory when there is no store at all, and
        // beside the real database otherwise. `opened.directory` reports the
        // chosen location even when the open failed, which is what keeps the
        // config file from moving on exactly those launches.
        let mcpConfigDirectory =
            opened.directory
            ?? FileManager.default.temporaryDirectory.appendingPathComponent(
                "gancho-uitest-mcp-\(UUID().uuidString)", isDirectory: true)
        self.mcpConfigDirectory = mcpConfigDirectory
        self.isProductionStoreLaunch = storeRequest == .production
        self.fullStore = grdb
        self.savedFilters = SavedFiltersController(store: grdb)
        self.grdbForEngines = grdb
        if let grdb {
            self.store = grdb
            self.migrationStore = grdb
        } else {
            let memoryStore = InMemoryClipboardStore()
            self.store = memoryStore
            self.migrationStore = memoryStore
        }
        let loadedRememberSearches =
            appDefaults.object(forKey: "remember-searches") as? Bool ?? true
        // Only for the real store: a test store must not settle its deletes.
        let deletions = DeletionCoordinator(
            journal: storeRequest == .production
                ? PendingDeletionJournal(defaults: appDefaults) : nil)
        self.deletions = deletions
        self.reuseController = ReuseController(
            store: self.store,
            usageStore: grdb,
            rememberSearches: loadedRememberSearches,
            deletionCoordinator: deletions,
            onRememberSearchesChanged: {
                appDefaults.set($0, forKey: "remember-searches")
            })
        // Beside the store, so a test store's reset can't remove a real state file.
        let syncStateURL = mcpConfigDirectory.appendingPathComponent(SyncStateStore.filename)
        self.syncOptIn = SyncOptIn.load(from: appDefaults, syncStateURL: syncStateURL)
        self.syncController = SyncController(
            store: grdb,
            stateStoreURL: syncStateURL,
            hasCloudKitEntitlement: {
                storeRequest.allowsCloudSync && CloudKitEntitlements.currentTaskAllowsSync()
            },
            makeEngine: Self.syncEngineFactory)
        let resolvedStore = self.store
        self.thumbnails = ClipThumbnailStore(imageData: { id in
            if case .binary(let data, _)? = try? await resolvedStore.content(for: id) {
                return data
            }
            return nil
        })
        let libraryReader = self.fullStore
        self.libraryThumbnails = GanchoDesign.ClipThumbnailStore(
            maxCached: 64, maxPixel: 256, skipsSensitiveClips: true, decodePriority: .utility,
            revision: { id in try? await libraryReader?.item(id: id) },
            imageData: { id in
                guard let reader = libraryReader, let item = try? await reader.item(id: id),
                    item.kind == .image, !ClipSafePresentation.requiresMasking(item),
                    item.expiresAt.map({ $0 > .now }) ?? true
                else { return nil }
                return try? await reader.thumbnailData(for: id)
            })

        var loadedMCPConfig = MCPServerConfig.load(fromStoreDirectory: mcpConfigDirectory)
        #if DEBUG
            // Only ever into a THROWAWAY store — seeding grants beside the
            // user's real database would rewrite their MCP config. The guard
            // used to read "a temp directory exists", which meant the same
            // thing by accident; now it says it.
            if ProcessInfo.processInfo.arguments.contains("-seed-mcp-grants"),
                storeRequest == .throwaway
            {
                loadedMCPConfig = Self.sampleMCPConfig()
                try? loadedMCPConfig.save(toStoreDirectory: mcpConfigDirectory)
            }
        #endif
        self.mcpConfig = loadedMCPConfig
        self.showsAgentReads =
            appDefaults.object(forKey: Self.showsAgentReadsKey) == nil
            || appDefaults.bool(forKey: Self.showsAgentReadsKey)

        var loadedPreferences = CapturePreferences.load(from: appDefaults)
        #if DEBUG
            // UI tests must not inherit a developer's persisted Private Mode state.
            // Keep the override in-memory so the real preference is untouched.
            if CommandLine.arguments.contains("-force-capture-active") {
                loadedPreferences.isPrivateModePaused = false
            }
        #endif
        var loadedIntelligence = IntelligencePreferences.load(from: appDefaults)
        secretExceptionKeyLoad = Self.loadSecretExceptionKey()
        loadedIntelligence.secretDetection.exceptionKey = secretExceptionKeyLoad.key
        intelligence = loadedIntelligence
        spotlightIndexing = appDefaults.object(forKey: "spotlightIndexing") as? Bool ?? true
        privateModeAutoOff = PrivateModeAutoOff.load(from: appDefaults)
        retentionPolicy = launchRetention
        appearance =
            AppearancePreference(rawValue: appDefaults.string(forKey: "appearance") ?? "")
            ?? .auto
        #if DEBUG
            let loadedAutoPauseOnScreenShare =
                CommandLine.arguments.contains("-disable-screen-share-auto-pause")
                ? false : appDefaults.object(forKey: "auto-pause-screen-share") as? Bool ?? true
        #else
            let loadedAutoPauseOnScreenShare =
                appDefaults.object(forKey: "auto-pause-screen-share") as? Bool ?? true
        #endif
        // Test hook: pin the FREE tier so the paywall flow is deterministic even
        // when `gancho-force-pro` is set in the environment (which would otherwise
        // force Pro and make `PaywallGatekeeper` suppress every trigger).
        let forceFreeTier = CommandLine.arguments.contains("-force-free-tier")
        tier = forceFreeTier ? .free : UserTier.load(from: appDefaults)

        let pasteboardAccessPolicy: any PasteboardAccessPolicy
        #if DEBUG
            if CommandLine.arguments.contains("-force-pasteboard-access-allowed") {
                pasteboardAccessPolicy = UITestAllowedPasteboardAccessPolicy()
            } else {
                pasteboardAccessPolicy = SystemPasteboardAccessPolicy()
            }
        #else
            pasteboardAccessPolicy = SystemPasteboardAccessPolicy()
        #endif
        let resolvedMonitor = MacPasteboardMonitor(
            reader: Self.pasteboardReaderForLaunch(),
            accessPolicy: pasteboardAccessPolicy,
            preferences: loadedPreferences)
        monitor = resolvedMonitor
        captureSaves = CaptureSaveQueue(pausesStarted: { resolvedMonitor.pausesStarted })
        let screenShareDetector = ScreenShareDetector()
        let manualOCR = ManualOCRSession()
        let screenTextWorkflow = ScreenTextWorkflow()
        let toasts = ToastPresenter(defaults: appDefaults)
        self.manualOCR = manualOCR
        self.screenTextWorkflow = screenTextWorkflow
        self.toasts = toasts
        copyHUD = CopyHUDPresenter(defaults: appDefaults)
        captureLifecycle = CaptureLifecycleController(
            monitor: resolvedMonitor,
            preferences: loadedPreferences,
            autoPauseOnScreenShare: loadedAutoPauseOnScreenShare,
            screenShareApp: { Self.sharingAppForLaunch(detector: screenShareDetector) },
            onPreferencesChanged: { preferences in
                preferences.save(to: appDefaults)
            },
            onPrivateModeEngaged: {
                // All entry points (Settings, menu and shortcut) reach this
                // callback. Cancelling here also prevents pause/resume from
                // reviving a selection or recognition already in flight. It
                // fires on the off → on TRANSITION only: hung off every
                // preferences save, flipping an unrelated capture toggle with
                // Private Mode already on would tear down in-flight OCR and
                // dismiss a visible toast along with its only affordance.
                screenTextWorkflow.cancel()
                manualOCR.cancel()
                toasts.dismiss()
            },
            onAutoPauseChanged: {
                appDefaults.set($0, forKey: "auto-pause-screen-share")
            },
            privateModeDuration: { PrivateModeAutoOff.load(from: appDefaults).duration })
        monitor.denylist = SourceAppDenylist.load(from: appDefaults)
        copyHUD.isAllowed = { [weak self] in
            guard let self else { return false }
            return !preferences.isPrivateModePaused && sharingAppName == nil
        }
        monitor.onCapture = { [weak self] capture in
            // A copy made here ends a paste-stack run; one from another device doesn't.
            if !capture.isFromUniversalClipboard { self?.endStackRun() }
            self?.ingest(capture)
        }
        monitor.onPrivateModeCopy = { [weak self] in
            self?.copyMerger.reset()
            self?.captureLifecycle.notePrivateModeCopy()
        }
        monitor.onIgnore = { [weak self] reason in
            guard let self else { return }
            privacyEvents.record(IgnoredCaptureEvent(reason: reason))
            Task {
                try? await fullStore?.recordPrivateSkippedCapture(
                    isProtected: reason.protectsSecrets, count: 1, at: .now)
            }
        }
        // Turning "remember searches" off promises the stored queries are
        // gone. Report a failed erase instead of leaving the toggle reading
        // "off" over a history that is still on disk.
        reuseController.setSearchHistoryClearFailureObserver { [weak self] in
            self?.diagnostics.record(
                String(localized: "Privacy"),
                String(
                    localized: "Stored searches couldn’t be erased. Try turning it off again."))
        }
        reuseController.setRecentItemsObserver { [weak self] _ in
            Task { await self?.refreshMenuBarClipCount() }
        }
        captureLifecycle.activate()
        observePrivacyTransitions()
        #if GANCHO_DIRECT_DOWNLOAD
            syncLicenseState()
        #endif
        #if DEBUG
            if CommandLine.arguments.contains("-start-capture-paused") {
                captureLifecycle.stopCapture()
            }
        #endif
        // UI-test hook: this seed must land BEFORE the launch pass, so the
        // receipt can only show its expiry if the scheduled pass really ran.
        let expiredSensitiveSeed = seedExpiredSensitiveClipIfRequested()
        let launchRetentionPass = scheduleRetention(after: expiredSensitiveSeed)
        scheduleSyncPoll()
        panel.attach(model: self)
        quickPaste.attach(model: self)
        detachedPeekWindows.attach(model: self)
        // The panel is `panel`'s to show, not AppKit's: brought back with a
        // bare order it is never key, so it can never resign key and its
        // auto-hide-on-focus-loss stays dead. See `ScreenTextWorkflow`.
        screenTextWorkflow.restoreWindow = { [weak self] window in
            guard let self else { return }
            guard panel.isPanelWindow(window) else {
                window.orderFrontRegardless()
                return
            }
            panel.show(model: self)
        }
        // Intents resolve the SAME model instance the UI uses.
        AppDependencyManager.shared.add(dependency: self)
        releaseShortcuts.onRelease(.togglePrivateMode) { [weak self] in
            self?.togglePrivateMode()
        }
        releaseShortcuts.onPaste(.cyclicPaste) { [weak self] in
            self?.cyclicPaste()
        }
        releaseShortcuts.onRelease(.copyScreenText) { [weak self] in
            self?.copyScreenText()
        }
        releaseShortcuts.onPaste(.pasteFromStack) { [weak self] in
            self?.pasteNextFromStack()
        }
        releaseShortcuts.onRelease(.pasteStackSkip) { [weak self] in
            self?.skipInStack()
        }
        releaseShortcuts.onRelease(.pasteStackBack) { [weak self] in
            self?.backInStack()
        }
        releaseShortcuts.onPaste(.pasteWithLastTransform) { [weak self] in
            self?.pasteClipboardThroughLastTransform()
        }
        Task { [weak self] in await self?.registerRecipeShortcuts() }
        // The run strip shows only while the panel is closed.
        for name in [Notification.Name.ganchoPanelDidShow, .ganchoPanelDidHide] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.refreshStackStrip() }
            }
        }
        monitor.recheckAccessOnActivation { [weak self] in
            self?.pausedForMenuBarUnavailable == false
        }

        // Sync status/idle mapping stays here (the views observe `syncStatus`);
        // the controller only drives the engine lifecycle and calls back.
        syncController.onStatus = { [weak self] status in self?.applySyncStatus(status) }
        syncController.onIdle = { [weak self] in self?.syncStatus = .idle }
        syncController.onWillEnable = { [weak self] in
            self?.promoteAutoAssignedRetentionIfNeeded()
        }
        #if DEBUG
            // A forced free tier never starts sync, so nothing replaces this state.
            if forceFreeTier, CommandLine.arguments.contains("-ui-test-sync-up-to-date") {
                syncStatus = .upToDate(at: nil)
            }
        #endif
        // Content-free sync-trouble trail → the Privacy Center's "Recent issues"
        // (fetched records that fail to decode/apply, non-transient save errors).
        syncController.diagnostics = diagnostics
        // The engine is push-driven while awake, but a sleeping Mac misses the
        // pushes for clips copied on other devices in the meantime — catch up
        // the moment the machine wakes. (Panel-open does the same for latency.)
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.syncController.syncNow() }
        }
        // StoreKit drives the tier: the listener catches renewals/refunds,
        // and a launch refresh reconciles against current entitlements.
        // StoreKit streams out-of-process tier changes. The direct-download
        // handler instead reconciles Polar on the scheduled launch
        // refresh below.
        (purchases as? StoreKitPurchaseHandler)?.onTierChange = { [weak self] tier in
            guard !forceFreeTier else { return }
            self?.applyTier(tier)
        }
        Task {
            await finishInterruptedDeletions()
            if forceFreeTier {
                applyTier(.free)  // deterministic free tier: skip StoreKit + forcePro
            } else {
                let generation = tierGeneration
                let entitled = await purchases.currentTier()
                if generation == tierGeneration, entitled != tier { applyTier(entitled) }
                #if DEBUG
                    if DebugFlags.forcePro, tier != .pro { applyTier(.pro) }
                #endif
                #if GANCHO_DIRECT_DOWNLOAD
                    // A cached Pro tier never reaches `applyTier` above.
                    syncLicenseState()
                    // Re-confirm the Polar license when it is due. This
                    // runs AFTER the offline tier is applied, so a slow or
                    // unreachable network never delays launch — and a revoked
                    // license still drops Pro on the next launch that reaches
                    // Polar.
                    if let license = purchases as? LicenseKeyPurchaseHandler {
                        if holdsUnverifiableLicense {
                            diagnostics.record(
                                AppLanguage.localizedString("License"),
                                AppLanguage.localizedString(
                                    "This build has no Polar identifiers; Pro is kept without checking."
                                ))
                        }
                        let generation = tierGeneration
                        let refreshed = await license.refreshIfNeeded()
                        if generation == tierGeneration, refreshed != tier {
                            applyTier(refreshed)
                        }
                    }
                #endif
            }
            configureSync()
        }
        startStoreKeyBrokerIfNeeded()
        Task { [weak self] in
            await self?.pruneExpiredArchivedCopiesIfNeeded()
            await self?.refreshRecoverableArchives()
        }
        // A data-loss-level storage failure also lands in the support log (the
        // banner already shouts; this keeps a copyable, timestamped trail).
        if storageIsEphemeral {
            diagnostics.record(
                String(localized: "Storage"),
                String(localized: "Couldn’t open secure storage — running in memory."))
        }
        configureNotchShelf()
        startAgentReadWatch()
        Task { await refreshRecents() }
        // Whatever waits on the seeds must also wait on the launch pass: the pass
        // is what turns the expired-secret seed into a receipt entry. Built in one
        // expression so the array stays a `let` the seed-waiting tasks can capture.
        let uiTestSeedTasks =
            seedUITestFixturesIfRequested()
            + (expiredSensitiveSeed.map { [$0, launchRetentionPass] } ?? [])
        publishUITestFixtureReadiness(after: uiTestSeedTasks)
        // Post-launch maintenance, sequential at utility priority once the UI
        // is wired up: the cosmetic legacy-preview backfill (moved off the
        // synchronous store open — it scanned image rows on every launch),
        // then the embedding refresh (a model bump leaves old vectors behind;
        // no-op while the pipeline version is unchanged), then the Spotlight
        // reconcile (repairs any curation change the app missed and applies
        // the toggle state). None of them ever touch capture or the first
        // panel open.
        // Curated-Spotlight coordinator: one reconcile worker for both the
        // launch repair and the bus-driven refresh. Reads the store and toggle
        // at reconcile time via `[weak self]`, so it always donates the current
        // set (and stays correct across a store re-key).
        let coordinator = SpotlightCoordinator(
            coalescer: SpotlightCoordinator.defaultCoalescer,
            reconcile: { [weak self] in
                guard let self, let store = fullStore else { return nil }
                return await spotlight.reconcile(store: store, enabled: spotlightIndexing)
            },
            onFailure: { [weak self] in
                self?.diagnostics.record(
                    String(localized: "Spotlight"),
                    String(localized: "Couldn’t update the Spotlight index."))
            })
        spotlightCoordinator = coordinator

        if let grdb {
            // The ordered post-launch maintenance pipeline (backfill → optional
            // embedding refresh → Spotlight reconcile). The order and the
            // gating live in the declared steps, not an inline Task, so they
            // are unit-tested in MaintenanceRunnerTests.
            let steps = [
                MaintenanceStep("legacy-preview-backfill") {
                    try? await grdb.backfillLegacyPreviews()
                },
                MaintenanceStep("image-size-backfill") { [weak self] in
                    var settled = 0
                    while let batch = try? await grdb.backfillImageSizes(), batch > 0 {
                        settled += batch
                    }
                    if settled > 0 { await self?.refreshRecents() }
                },
                MaintenanceStep("embedding-refresh", isEnabled: intelligence.semanticSearch) {
                    await EmbeddingRefreshService().run(store: grdb)
                },
                // Same reconcile worker the bus uses — repairs any curation
                // change missed while not running and applies the toggle state.
                MaintenanceStep("spotlight-reconcile") {
                    await coordinator.reconcileNow()
                },
                // Reclaims blobs a crash or an interrupted write left behind;
                // the age gate spares files an in-flight write still needs.
                MaintenanceStep("orphaned-blob-sweep") {
                    _ = try? await grdb.removeOrphanedBlobs(
                        olderThan: .now.addingTimeInterval(-3_600))
                },
                MaintenanceStep("reviewed-image-sweep") { [weak self] in
                    await self?.removeUnservedReviewedImages()
                },
                MaintenanceStep("up-next-log-tidy") { [weak self] in
                    await self?.tidyUpNextLog()
                }
            ]
            Task(priority: .utility) { await MaintenanceRunner().run(steps) }
        }

        Signpost.launchToStoreReady.end(launchInterval)

        reloadSavedFilters()
        coordinator.start(subscribingTo: storeChanges)

        #if DEBUG
            UITestWindowSnapshot.installIfRequested()
        #endif

        self.uiTestSeedTasks = uiTestSeedTasks
    }

    /// Presents launch-time windows after `applicationDidFinishLaunching` has
    /// set the activation policy, appearance, and menu-bar status item.
    func presentLaunchWindows() {
        guard !hasPresentedLaunchWindows else { return }
        hasPresentedLaunchWindows = true
        if CommandLine.arguments.contains("-open-quick-paste-on-launch") {
            openUITestWindowsIfRequested(afterSeeds: uiTestSeedTasks)
            return
        }
        switch LaunchPresentation.decide(
            opensPanel: CommandLine.arguments.contains("-open-panel-on-launch"),
            forcesWelcome: CommandLine.arguments.contains("-open-welcome-on-launch"),
            hasSeenWelcome: hasSeenWelcome,
            monitorStatus: monitor.status)
        {
        case .panel:
            showPanelOnLaunchForUITest(afterSeeds: uiTestSeedTasks)
        case .welcome:
            welcomeWindow.show(model: self)
        case .pasteboardPermission:
            permissionWindow.show(model: self)
        case .menuBarOnly:
            break
        }
        openUITestWindowsIfRequested(afterSeeds: uiTestSeedTasks)
    }

    /// Current OS pasteboard-privacy verdict from the monitor's injected policy.
    var pasteboardAccessVerdict: PasteboardAccessVerdict {
        monitor.currentAccessVerdict
    }

    /// Re-checks macOS pasteboard access unless capture is intentionally paused
    /// while the menu-bar icon is unavailable.
    func recheckPasteboardAccess() {
        guard !pausedForMenuBarUnavailable else { return }
        monitor.recheckAccess()
    }

    /// Clears double-copy pairing state whenever Private Mode or screen sharing starts.
    private func observePrivacyTransitions() {
        withObservationTracking {
            _ = preferences.isPrivateModePaused
            _ = sharingAppName
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if preferences.isPrivateModePaused || sharingAppName != nil {
                    copyMerger.reset()
                    cancelPendingNotSecret()
                }
                observePrivacyTransitions()
            }
        }
    }

    private func applyAppearance() {
        NSApplication.shared.appearance = appearance.nsAppearance
    }

    // MARK: - Capture pipeline

    @discardableResult
    func ingest(_ capture: PasteboardCapture) -> Task<Void, Never>? {
        // Universal Clipboard delivers a copy made on another device. If that
        // device runs gancho it captures and syncs the original — already
        // enriched (title/OCR) — so re-capturing the remote copy here only
        // duplicates what sync brings, minus the enrichment. And if the origin
        // isn't gancho, the user never chose to save it. Either way, skip it;
        // this also keeps cross-device capture consistent with iOS's consensual
        // model (the origin device decides, the rest receive via sync).
        guard !capture.isFromUniversalClipboard else { return nil }
        // Merging decides from the previous capture's clip, so captures land in order.
        return captureSaves.enqueue(afterPrevious: preferences.mergeDoubleCopies) {
            if await self.mergeDoubleCopyIfNeeded(capture) { return }
            guard let outcome = await self.saveCapture(capture) else { return }
            self.scheduleExternalSecretClearIfNeeded(for: outcome, capture: capture)
            self.noteIngestedForMerge(capture, outcome: outcome)
            self.offerCopyActions(for: outcome, capture: capture)
            self.enrich(outcome)
        }
    }

    /// Empties the clipboard later when another app copied a secret into it.
    private func scheduleExternalSecretClearIfNeeded(
        for outcome: ClipIngestionCoordinator.Outcome, capture: PasteboardCapture
    ) {
        guard
            let changeCount = ExternalSecretAutoClearPolicy.changeCountToClear(
                for: capture, requiresMasking: outcome.copyRequiresMasking,
                enabled: preferences.autoClearExternalSecrets)
        else { return }
        copier.scheduleExternalSecretClear(of: outcome.item.id, at: changeCount) { [weak self] in
            guard let self,
                ExternalSecretAutoClearPolicy.shouldShowClearedToast(
                    privateMode: preferences.isPrivateModePaused,
                    sharingScreen: sharingAppName != nil,
                    hasVisibleAction: toasts.visibleAction != nil)
            else { return }
            toasts.show(GanchoToast(message: "Secret cleared from clipboard"))
        }
    }

    /// Stores one capture through the coordinator and refreshes the history;
    /// nil when the write failed.
    func saveCapture(
        _ capture: PasteboardCapture, forceSecretDetection: Bool = false
    ) async -> ClipIngestionCoordinator.Outcome? {
        var configuration = ingestionConfiguration()
        if forceSecretDetection { configuration.detectSecrets = true }
        // Closed by the coordinator the moment the insert phase ends, on
        // success and on failure both — NOT when `ingest` returns. `ingest`
        // also awaits the sync enqueue, which builds `CKSyncEngine` on
        // first use, and folding CloudKit setup into a capture metric would
        // make the first capture after launch an outlier about something
        // else entirely.
        let ingestInterval = Signpost.captureToInsert.begin()
        let outcome: ClipIngestionCoordinator.Outcome
        do {
            outcome = try await ingestionCoordinator.ingest(
                capture,
                configuration: configuration,
                store: store,
                syncEngine: syncController.engine,
                didFinishInsert: { Signpost.captureToInsert.end(ingestInterval) })
        } catch is OversizedCapture {
            privacyEvents.record(IgnoredCaptureEvent(reason: .oversizedPayload))
            try? await fullStore?.recordPrivateSkippedCapture(
                isProtected: false, count: 1, at: capture.capturedAt)
            diagnostics.record(
                String(localized: "Capture"),
                String(localized: "Skipped a copied clip larger than the capture limit."))
            toasts.show(GanchoToast(message: "Too large to save", style: .warning))
            return nil
        } catch {
            diagnostics.record(
                String(localized: "Capture"), String(localized: "Couldn’t save a copied clip."))
            return nil
        }
        try? await fullStore?.recordPrivateCapture(
            sourceAppBundleID: capture.sourceAppBundleID,
            count: 1,
            at: capture.capturedAt)
        await refreshRecents()
        notifyStoreChanged(for: .captured)
        return outcome
    }

    func ingestionConfiguration() -> ClipIngestionCoordinator.Configuration {
        retrySecretExceptionKeyIfLocked()
        return ClipIngestionCoordinator.Configuration(
            sensitiveLifetime: retentionPolicy.sensitiveLifetime,
            detectSecrets: intelligence.detectSecrets,
            tier: tier,
            intelligence: intelligence,
            allowsFreeTitle: freeAITitlesRemaining > 0,
            sourceDeviceName: PlatformDeviceProvenance.currentDeviceName())
    }

    #if DEBUG
        private static func sampleMCPConfig() -> MCPServerConfig {
            let now = Date()
            let context = MCPContextPack(
                name: "Favorites · last 7 days",
                boardID: Pinboard.favoritesID,
                boardName: "Favorites",
                timeScope: .lastWeek)
            return MCPServerConfig(
                isEnabled: true,
                grants: [
                    MCPClientGrant(
                        id: UUID(uuidString: "A1000000-0000-4000-8000-000000000001")!,
                        clientName: "Claude Desktop",
                        scope: .all,
                        accessMode: .readOnly,
                        contextPack: context,
                        createdAt: now.addingTimeInterval(-3_600),
                        expiresAt: now.addingTimeInterval(6 * 86_400)),
                    MCPClientGrant(
                        id: UUID(uuidString: "A1000000-0000-4000-8000-000000000002")!,
                        clientName: "Cursor",
                        scope: .metadata,
                        accessMode: .readOnly,
                        contextPack: context,
                        createdAt: now.addingTimeInterval(-10 * 86_400),
                        expiresAt: now.addingTimeInterval(-3 * 86_400)),
                    MCPClientGrant(
                        id: UUID(uuidString: "A1000000-0000-4000-8000-000000000003")!,
                        clientName: "Local scripts",
                        scope: .boards,
                        accessMode: .readWrite,
                        contextPack: context,
                        createdAt: now.addingTimeInterval(-2 * 86_400),
                        expiresAt: now.addingTimeInterval(5 * 86_400),
                        revokedAt: now.addingTimeInterval(-300))
                ])
        }
    #endif
    /// Pro-tier async enrichment — never blocks capture: OCR makes image
    /// clips searchable; the tiered annotator titles text clips.
    func enrich(_ outcome: ClipIngestionCoordinator.Outcome) {
        guard !outcome.enrichment.isEmpty, let fullStore else { return }
        let syncEngine: (any SyncEngine)? =
            syncController.isEnabled
            ? ExistingClipsSyncEngine(syncController.engine, store: fullStore) : nil
        Task(priority: .utility) { [enrichmentScheduler] in
            // Bounded: a burst of copies used to leave one enrichment in
            // flight per clip, each holding its own model session and
            // competing for the same Neural Engine.
            await enrichmentScheduler.run(copiedAt: outcome.item.createdAt) {
                await ingestionCoordinator.enrich(
                    outcome,
                    store: fullStore,
                    syncEngine: syncEngine
                ) { @MainActor [self] in
                    if outcome.enrichment.usesFreeTitle {
                        consumeFreeAITitle()
                        // The moment the taste runs out is the conversion
                        // moment: a gentle, tappable nudge — never an
                        // interrupting gateway.
                        if freeAITitlesRemaining == 0 { showAITasteEndedNudge() }
                    }
                    await refreshRecents()
                    notifyStoreChanged(for: .captured)
                }
            }
        }
    }

    /// Re-reads the saved-filter definitions, retrying the legacy import as
    /// well. Runs at launch and every time the Library is presented, so a
    /// read that failed once is retried by reopening the window.
    func reloadSavedFilters() {
        Task { await savedFilters.load(migrating: defaults) }
    }

    func refreshRecents() async {
        await reuseController.refreshRecents()
    }

    // MARK: - Actions

    /// The real paste-back service or, in DEBUG UI tests only, one that writes
    /// nothing and posts nothing. `-ui-test-paste-sink pasted` answers as if
    /// Accessibility were granted; `-ui-test-paste-sink copy-only` — like any
    /// other value, or none — answers copy-only. Those two spellings are the
    /// only ones a test should pass, so a reader never has to guess whether an
    /// invented third value means something. The flag's presence also keeps
    /// manual OCR from writing the clipboard (`writeManualText`) and from
    /// launching a browser or mail client (`openRecognizedEntity`): every
    /// side effect that would leave the test process is behind it.
    /// It fails safe: a mistyped value still never reaches the real pasteboard
    /// or types ⌘V into whatever app is frontmost.
    private func makePasteBackService() -> PasteBackService {
        #if DEBUG
            if let index = CommandLine.arguments.firstIndex(of: "-ui-test-paste-sink") {
                let answersPasted =
                    CommandLine.arguments.indices.contains(index + 1)
                    && CommandLine.arguments[index + 1] == "pasted"
                return PasteBackService(
                    copier: copier,
                    poster: UITestDiscardingKeyEventPoster(),
                    isAccessibilityTrusted: { answersPasted })
            }
        #endif
        return PasteBackService(copier: copier)
    }

    private func makeCopier() -> SecretAwareCopier {
        var writer: any PasteboardWriting = SystemPasteboardWriter()
        #if DEBUG
            // UI automation must never replace the user's clipboard.
            if CommandLine.arguments.contains("-ui-test-paste-sink") {
                writer = UITestDiscardingPasteboardWriter()
            }
        #endif
        return SecretAwareCopier(
            writer: writer,
            policy: { [weak self] in self?.intelligence.secretDetection ?? .default },
            onSecret: { [weak self] insteadOfPaste in
                self?.showCopiedSecretToast(insteadOfPaste: insteadOfPaste)
            })
    }

    /// The paste sequence every entry point below shares; see `PasteBackWorkflow`.
    private var pasteBackWorkflow: PasteBackWorkflow { pasteBackWorkflow(concealed: false) }

    /// Fetches up to 9 active clips ordered purely by recency for the Quick Paste
    /// mini-list, over-fetching to survive any clips hidden in an Undo window.
    /// Nil when the store read fails, so an empty list never hides a full history.
    func quickPasteItems() async -> [ClipItem]? {
        let fetchLimit = QuickPasteSelection.fetchLimit(
            pendingDeletionCount: pendingDeletionIDs.count)
        let orderByLastUsed = panel.movePastedToTop
        do {
            let fetched: [ClipItem]
            if let fullStore {
                fetched = try await fullStore.recentForQuickPaste(
                    limit: fetchLimit, orderByLastUsed: orderByLastUsed)
            } else {
                // In-memory fallback: pins float in `items`, so sort the whole history.
                let all = try await store.items(offset: 0, limit: store.count())
                fetched = ClipItem.quickPasteOrdered(all, orderByLastUsed: orderByLastUsed)
            }
            return QuickPasteSelection.visibleItems(
                from: fetched, pendingDeletionIDs: pendingDeletionIDs)
        } catch {
            diagnostics.record(
                String(localized: "Quick Paste"),
                String(localized: "Couldn’t load recent clips."))
            return nil
        }
    }

    /// The shared paste sequence. `concealed` is set for a secret: the
    /// pasteboard write then carries the concealed/transient markers, stays on
    /// this Mac and is cleared after a short while. Nil leaves the check, of
    /// each of `parts` too, to the paste.
    private func pasteBackWorkflow(
        concealed: Bool?, parts: ClipParts? = nil
    ) -> PasteBackWorkflow {
        // Nil while Gancho's own panel is open again. That drops only a paste that
        // waited for iPhone Mirroring or that is meant for a single app.
        let currentTarget: @MainActor () -> String? = { [weak self] in
            guard let self, !panel.isVisible, !quickPaste.isVisible else { return nil }
            return currentReuseTargetBundleID()
        }
        return PasteBackWorkflow(
            effects: .init(
                hidePanel: { [quickPaste, panel, detachedPeekWindows] in
                    quickPaste.hide()
                    panel.noteCompletedAction(dismissesPanel: true)
                    panel.hide()
                    detachedPeekWindows.yieldKeyFocusIfNeeded()
                },
                // One beat for focus to return to the app the user was in.
                waitForFocusToReturn: {
                    try? await Task.sleep(for: .milliseconds(80))
                },
                currentTarget: currentTarget,
                // Read after the focus hand-back: ⌘V goes to the app in front now.
                paste: { [pasteBack] content, asPlainText in
                    await pasteBack.pasteIntoFrontApp(
                        content, asPlainText: asPlainText, concealed: concealed, parts: parts,
                        currentTarget: currentTarget)
                },
                noticeCopyOnly: { [weak self] in self?.showCopyOnlyToast() },
                noticeSwitchedApps: { [toasts] in
                    toasts.show(
                        GanchoToast(
                            message: "You switched apps, so nothing was pasted.", style: .warning))
                },
                noticeSecretNotPasted: { [toasts] in
                    toasts.show(
                        GanchoToast(
                            message: "Secret not pasted: it stays on this Mac", style: .warning))
                }))
    }

    func detachPeek(
        item: ClipItem,
        text: String,
        isTextEditable: Bool,
        seed: DetachedPeekTransformSeed = DetachedPeekTransformSeed()
    ) {
        guard !ClipSafePresentation.requiresMasking(item),
            !pendingDeletionIDs.contains(item.id),
            item.expiresAt.map({ $0 > .now }) ?? true,
            !DetachedPeekContent(text: text, seed: seed).revealedTexts.contains(
                where: shouldConcealText)
        else { return }
        detachedPeekWindows.open(
            item: item, text: text, isTextEditable: isTextEditable, seed: seed, model: self)
    }

    /// Fetches active, non-archived, unexpired clip metadata across both
    /// durable and fallback in-memory stores.
    func visibleItem(id: UUID, now: Date = .now) async throws -> ClipItem? {
        if let fullStore {
            return try await fullStore.visibleItem(id: id, now: now)
        }
        guard let item = try await store.item(id: id),
            item.expiresAt.map({ $0 > now }) ?? true
        else { return nil }
        return item
    }

    /// Writes a clip's stored content to the system pasteboard after re-checking
    /// that it is still non-sensitive, unpaused, and unedited during the read.
    func copyClip(_ clip: ClipItem) {
        Task {
            let notice = await copier.copyClip(
                id: clip.id, metadata: { try await self.visibleItem(id: $0) },
                content: { try await self.store.content(for: $0) },
                isAllowed: {
                    !preferences.isPrivateModePaused && !pendingDeletionIDs.contains(clip.id)
                })
            guard let notice else { return }
            panel.noteCompletedAction(dismissesPanel: false)
            confirmCopy(notice)
        }
    }

    /// True when text matches secret detection or an always-masked kind.
    func shouldConcealText(_ text: String) -> Bool {
        SensitiveDataDetector().shouldConceal(text, policy: intelligence.secretDetection)
    }

    /// Off the main actor: a peek re-checks this on every text or transform change.
    func revealsSecret(_ content: DetachedPeekContent) async -> Bool {
        let policy = intelligence.secretDetection
        return await Task.detached(priority: .userInitiated) {
            content.revealedTexts.contains {
                SensitiveDataDetector().shouldConceal($0, policy: policy)
            }
        }.value
    }

    /// Copies plain text; a secret is concealed, and the user is told. `parts`
    /// are the pieces of a merged clip that `text` holds, checked one by one too.
    @discardableResult
    func writeTextToPasteboard(
        _ text: String, parts: [String], concealed: Bool = false
    ) -> SecretAwareCopier.Notice {
        copier.copy(.text(text), parts: parts, asPlainText: true, concealed: concealed)
    }

    func copyText(_ text: String, parts: [String]) {
        confirmCopy(writeTextToPasteboard(text, parts: parts))
    }

    /// Shows "Copied", unless the user was already told the copy is a secret.
    func confirmCopy(_ notice: SecretAwareCopier.Notice) {
        guard notice == .copied else { return }
        toasts.show(GanchoToast(message: "Copied"))
    }

    /// Paste a stored clip into the frontmost app (panel Enter / menu click).
    @discardableResult
    func paste(_ item: ClipItem, asPlainText: Bool = false) -> Task<Void, Never> {
        let delivery = pasteDelivering(item, asPlainText: asPlainText)
        return Task { _ = await delivery.value }
    }

    /// `paste` that also reports whether the clip could be loaded at all.
    func pasteDelivering(
        _ item: ClipItem, asPlainText: Bool = false
    ) -> Task<
        PasteBackDelivery, Never
    > {
        guard !pendingDeletionIDs.contains(item.id) else { return Task { .unavailable } }
        let intendedTarget = currentReuseTargetBundleID()
        return Task {
            // Paste action → event posted. The target app's behavior and the
            // reuse bookkeeping are deliberately outside the interval, and an
            // unreadable clip closes it too, so it never reads as an eternal paste.
            let interval = Signpost.pasteDispatch.begin()
            let content = try? await store.content(for: item.id)
            let delivery = await pasteBackWorkflow(
                concealed: ClipSafePresentation.requiresMasking(item) ? true : nil,
                parts: item.parts
            ).deliver(
                content,
                asPlainText: asPlainText,
                intendedTarget: intendedTarget,
                endInterval: { Signpost.pasteDispatch.end(interval) },
                recordReuse: { confirmedTarget in
                    await recordSuccessfulReuse(
                        .paste, items: [item], targetBundleID: confirmedTarget)
                })
            guard case .delivered(let outcome) = delivery else { return delivery }
            if outcome == .pasted, asPlainText {
                toasts.show(GanchoToast(message: "Pasted as plain text"))
            }
            await recordPasteReuse(of: item, delivery: delivery)
            return delivery
        }
    }

    func privateActivityReceipt() async -> PrivateActivityReceipt {
        (try? await fullStore?.privateActivityReceipt(now: .now)) ?? .empty()
    }

    func clearPrivateActivityReceipt() async {
        try? await fullStore?.clearPrivateActivityReceipt()
    }

    /// How many clips without a sync record this Mac's key can't open. A failed
    /// scan reads as zero and is recorded in Recent issues.
    func unrecoverableClipCount() async -> Int {
        guard let fullStore else { return 0 }
        do {
            return try await fullStore.unrecoverableLocalClipIDs().count
        } catch is CancellationError {
            return 0
        } catch {
            diagnostics.record(
                String(localized: "History"),
                String(localized: "Couldn’t check for unreadable clips."))
            return 0
        }
    }

    /// Synced clips this Mac's key can't open that iCloud couldn't restore. A
    /// failed scan reads as zero and is recorded in Recent issues.
    func unrecoverableSyncedClipCount() async -> Int {
        guard let fullStore else { return 0 }
        do {
            return try await fullStore.unrecoverableSyncedClipIDs().count
        } catch is CancellationError {
            return 0
        } catch {
            diagnostics.record(
                String(localized: "History"),
                String(localized: "Couldn’t check for unreadable clips."))
            return 0
        }
    }

    func removeUnrecoverableClips() async {
        guard let fullStore,
            let outcome = await UnrecoverableClipRemoval().remove(scanner: fullStore)
        else { return }
        reportDeletionFailure(outcome)
        await refreshRecents()
        notifyStoreChanged(for: .clips)
    }

    private func recordSuccessfulReuse(
        _ route: ReuseRoute,
        items: [ClipItem],
        itemCount: Int? = nil,
        targetBundleID: String?
    ) async {
        let count = itemCount ?? items.count
        guard count > 0 else { return }
        // Local and content-free: the first paste-back ever, by any route.
        if route.isPasteBack {
            if defaults.object(forKey: PanelFirstRunStage.pasteBackKey) == nil {
                defaults.set(Date().timeIntervalSince1970, forKey: PanelFirstRunStage.pasteBackKey)
            }
            defaults.set(
                defaults.integer(forKey: "pasteback-count") + count, forKey: "pasteback-count")
        }
        try? await fullStore?.recordPrivateReuse(
            targetAppBundleID: targetBundleID, itemCount: count, at: .now)
        if route.isPasteBack { recordUpNextPastes(items, targetBundleID: targetBundleID) }
    }

    /// Where a paste lands, kept current while the panel is up so the dock
    /// and the footer can name it.
    private(set) var pasteTarget = PanelPasteTarget()

    func refreshPasteTarget() {
        var bundleID = currentReuseTargetBundleID()
        var name = bundleID.flatMap { _ in
            NSWorkspace.shared.frontmostApplication?.localizedName
        }
        #if DEBUG
            // UI tests activate Gancho itself, so fixtures name a target.
            if let index = CommandLine.arguments.firstIndex(of: "-ui-test-paste-target"),
                CommandLine.arguments.indices.contains(index + 1)
            {
                name = CommandLine.arguments[index + 1]
            }
            if let index = CommandLine.arguments.firstIndex(of: "-ui-test-paste-target-bundle-id"),
                CommandLine.arguments.indices.contains(index + 1)
            {
                bundleID = CommandLine.arguments[index + 1]
            }
        #endif
        let next = PanelPasteTarget(
            appName: name, bundleID: bundleID, canPostPaste: pasteBack.canPostPaste)
        if pasteTarget != next { pasteTarget = next }
        refreshUpNext()
    }

    /// The production panel is nonactivating, so the OS frontmost application
    /// remains the intended destination while Gancho floats above it. UI tests
    /// activate Gancho itself; treat that as unknown rather than recording a
    /// false self-target.
    func currentReuseTargetBundleID() -> String? {
        let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        guard bundleID != Bundle.main.bundleIdentifier else { return nil }
        return bundleID
    }

    func finishOnboarding(openPanel: Bool) {
        defaults.set(true, forKey: "has-seen-welcome")
        welcomeWindow.close()
        if openPanel { panel.show(model: self) }
    }

    /// The ⌘↑ recall list for the panel's search field, newest first.
    func recentSearches() async -> [String] {
        await reuseController.recentSearches()
    }

    /// A drop target accepted a dragged-out clip — the drag equivalent of a
    /// paste for ranking: bump frecency and remember the search that found the
    /// clip. Called once per drag session, however many representations the
    /// target loads. No move-to-top: the drag came FROM the visible list, and
    /// reordering it mid-interaction would yank rows out from under the user.
    func noteDragOutDelivered(_ item: ClipItem) async {
        await noteDragOutDelivered([item])
    }

    /// Records every clip represented by one successful multi-file drop while
    /// presenting at most one reuse suggestion for the session.
    func noteDragOutDelivered(_ items: [ClipItem]) async {
        guard !items.isEmpty else { return }
        let targetBundleID = currentReuseTargetBundleID()
        var firstSuggestion: ClipItem?
        for item in items {
            if let suggestion = await reuseController.recordDragDelivery(of: item),
                firstSuggestion == nil
            {
                firstSuggestion = suggestion
            }
        }
        if let firstSuggestion { await presentReuseSuggestion(firstSuggestion) }
        await recordSuccessfulReuse(
            .drag, items: items, targetBundleID: targetBundleID)
    }

    /// Paste with a pure transform applied at paste time.
    func paste(_ item: ClipItem, transform: PasteTransform) {
        guard !pendingDeletionIDs.contains(item.id) else { return }
        let intendedTarget = currentReuseTargetBundleID()
        Task {
            // Rich text transforms through its words; images and files cannot.
            guard let text = (try? await store.content(for: item.id))?.plainText else {
                paste(item, asPlainText: transform == .plainText)
                return
            }
            let transformed = transform.apply(to: text)
            let parts = item.parts?.split(text) ?? []
            let kept = ClipParts.kept(parts + parts.map(transform.apply), in: transformed)
            let isConcealed =
                ClipSafePresentation.requiresMasking(item)
                || ([transformed] + kept).contains(where: shouldConcealText)
            let delivery = await pasteBackWorkflow(concealed: isConcealed).deliver(
                .text(transformed),
                asPlainText: true,
                intendedTarget: intendedTarget,
                recordReuse: { confirmedTarget in
                    await recordSuccessfulReuse(
                        .transform, items: [item], targetBundleID: confirmedTarget)
                })
            await recordPasteReuse(of: item, delivery: delivery)
        }
    }

    /// Ranking signals for a delivered clip, including its paste time.
    private func recordPasteReuse(of item: ClipItem, delivery: PasteBackDelivery) async {
        guard case .delivered(let outcome) = delivery else { return }
        if let suggestion = await reuseController.recordPaste(
            of: item, pasted: delivery.stampsPasteTime),
            shouldPresentReuseSuggestion(after: outcome)
        {
            await presentReuseSuggestion(suggestion)
        }
    }

    /// Operational paste feedback outranks optional curation: a copy-only paste
    /// is already showing the Accessibility notice, so no suggestion competes
    /// with it. UI tests reach the suggestion honestly, through
    /// `-ui-test-paste-sink pasted`, rather than through an exception here.
    private func shouldPresentReuseSuggestion(after outcome: PasteBackOutcome) -> Bool {
        outcome == .pasted
    }

    /// Turns the exact-threshold signal into one non-blocking curation action.
    /// A confident board has priority over snippet promotion so the user never
    /// receives two competing suggestions for the same demonstrated reuse.
    private func presentReuseSuggestion(_ item: ClipItem) async {
        if let board = await suggestedBoard(for: item) {
            toasts.show(
                GanchoToast(
                    message: "Add to \(board.name)?",
                    style: .suggestion,
                    action: ToastAction(
                        title: "Add", accessibilityIdentifier: "reuse-suggestion-action"
                    ) { [weak self] in
                        self?.assign(item, toBoard: board)
                    }),
                duration: .seconds(8))
            return
        }
        toasts.show(
            GanchoToast(
                message: "Used \(item.uses) times — save as a snippet?",
                style: .suggestion,
                action: ToastAction(
                    title: "Save as snippet",
                    accessibilityIdentifier: "reuse-suggestion-action"
                ) { [weak self] in
                    self?.promoteToSnippet(item)
                }),
            duration: .seconds(8))
    }

    /// Paste-back degraded to copy-only (Accessibility off): tell the user and
    /// offer a one-tap path to enable it.
    private func showCopyOnlyToast() {
        toasts.show(copyOnlyToast, duration: .seconds(5))
    }

    private var copyOnlyToast: GanchoToast {
        GanchoToast(
            message: "Copied — enable \(PastePermissionPane().settingsName) to paste directly",
            style: .warning,
            action: ToastAction(title: "Enable") { [weak self] in
                self?.requestAccessibilityPrompt()
            })
    }

    private func showCopiedSecretToast(insteadOfPaste: Bool) {
        var toast = insteadOfPaste ? copyOnlyToast : GanchoToast(message: "Copied")
        toast.detail = "Secret — stays on this Mac and clears in a minute"
        toasts.show(toast, duration: .seconds(5))
    }

    /// One-time conversion nudge the moment the free AI-title taste runs out.
    private func showAITasteEndedNudge() {
        toasts.show(
            GanchoToast(
                message: "Loved the smart AI titles? Pro keeps them on every clip",
                action: ToastAction(title: "See Pro") { [weak self] in
                    guard let self else { return }
                    paywallWindow.show(trigger: .freeLimitReached, model: self)
                }),
            duration: .seconds(6))
    }

    /// Show the system paste-back prompt (it pre-adds Gancho to the list) and
    /// open System Settings, so the user can enable direct pasting without
    /// hunting for the app.
    func requestAccessibilityPrompt() {
        // `kAXTrustedCheckOptionPrompt` is imported as a global var that Swift 6
        // flags as not concurrency-safe; its value is this stable API string.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        if let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        {
            NSWorkspace.shared.open(url)
        }
    }

    /// Insert a snippet by keyword: fill its placeholders, paste the result,
    /// leave the caret at its {cursor}, and bump the usage count. Empty values
    /// means a non-template snippet (or fields left blank → their defaults apply).
    func pasteSnippet(
        _ snippet: ClipItem, values: [String: String], dates: [Int: Date] = [:]
    ) {
        guard fullStore != nil else { return }
        let intendedTarget = currentReuseTargetBundleID()
        Task {
            let body = await clipboardPastes.whilePanelOpen { await snippetBody(for: snippet) }
            guard let body, !Task.isCancelled else { return }
            guard !snippet.isLiteralText, SnippetTemplate.clipboardOffsets(in: body).contains(0)
            else {
                await deliverSnippet(
                    snippet, body: body, values: values, dates: dates, into: intendedTarget)
                return
            }
            clipboardPastes.run(endsWithPanel: true) { [self] token in
                await deliverSnippet(
                    snippet, body: body, values: values, dates: dates, into: intendedTarget,
                    gateToken: token)
            }
        }
    }

    private func deliverSnippet(
        _ snippet: ClipItem, body: String, values: [String: String], dates: [Int: Date],
        into intendedTarget: String?, gateToken: ClipboardPasteGate.Token? = nil
    ) async {
        let rendered: SnippetTemplate.Rendered
        if snippet.isLiteralText {
            rendered = SnippetTemplate.Rendered(text: body, charactersAfterCursor: nil)
        } else {
            // Read first: delivering overwrites the clipboard.
            let clipboard = await clipboardPlaceholderValues(in: body)
            guard !Task.isCancelled else { return }
            rendered = SnippetTemplate.render(
                body, values: values, dates: dates, clipboard: clipboard)
        }
        if let gateToken {
            clipboardPastes.beginDelivery(gateToken)
        }
        let kept = ClipParts.kept(snippet.parts?.split(body) ?? [], in: rendered.text)
        let delivery = await pasteBackWorkflow(
            concealed: ([rendered.text] + kept).contains(where: shouldConcealText)
        ).deliver(
            .text(rendered.text),
            asPlainText: false,
            intendedTarget: intendedTarget,
            onlyIntoIntended: true,
            recordReuse: { confirmedTarget in
                await recordSuccessfulReuse(
                    .snippet, items: [snippet], targetBundleID: confirmedTarget)
            })
        guard case .delivered(let outcome) = delivery else { return }
        if outcome == .pasted, let back = rendered.charactersAfterCursor {
            await moveCaretAfterPaste(by: back, in: intendedTarget)
        }
        await reuseController.recordSnippetPaste(
            of: snippet, pasted: delivery.stampsPasteTime)
    }

    /// The snippet invoked by an exact keyword, if any (the panel's expansion).
    func snippet(matchingKeyword keyword: String) async -> ClipItem? {
        (try? await fullStore?.snippet(matchingKeyword: keyword))
    }

    // MARK: - Smart paste (deterministic + on-device Apple Intelligence)

    let intelligenceFacade = ClipIntelligenceFacade()

    /// Smart Paste affordances appear when the user kept the feature on.
    /// Deterministic actions such as PII redaction do not need Apple
    /// Intelligence, so the UI must not hide the entire menu behind model
    /// availability.
    var smartPasteAvailable: Bool {
        intelligence.smartPaste
    }

    /// Model-backed rewrites require Apple Intelligence in
    /// addition to the user's Smart Paste opt-in.
    var smartPasteModelAvailable: Bool {
        intelligence.smartPaste && translationEngines.modelAvailable()
    }

    func smartPaste(_ text: String, action: SmartPasteAction) async -> String? {
        await intelligenceFacade.transform(text, action: action)
    }

    private var translationEngines: TranslationEngines {
        #if DEBUG
            if CommandLine.arguments.contains("-ui-test-installed-translation"),
                CommandLine.arguments.contains("-use-temp-durable-store")
            {
                return CommandLine.arguments.contains("-ui-test-stalled-translation")
                    ? TranslationUITestFixture.stalledEngines : TranslationUITestFixture.engines
            }
        #endif
        return .live
    }

    func translationDestinations(_ text: String) async throws -> [TranslationDestination] {
        try await intelligenceFacade.translationDestinations(
            text, enabled: smartPasteAvailable, engines: translationEngines)
    }

    func smartTranslate(_ text: String, to target: Locale.Language) async -> String? {
        await intelligenceFacade.translate(text, to: target, engines: translationEngines)
    }

    // MARK: - Ask your clipboard (grounded on-device QA)

    /// A grounded answer plus the clips it was drawn from (for citing/pasting).
    struct ClipboardAnswer: Identifiable, Sendable {
        let id = UUID()
        let answer: String
        let sources: [ClipItem]
    }

    var askAvailable: Bool {
        #if DEBUG
            // Shows the row on runners without the on-device model; asking still answers unavailable.
            if CommandLine.arguments.contains("-ui-test-show-ask"),
                CommandLine.arguments.contains("-use-temp-durable-store")
            {
                return true
            }
        #endif
        return ClipIntelligenceFacade.askAvailable
    }

    /// Maps the shared ask-your-clipboard outcome onto this app's localized
    /// answer copy. Retrieval, the sensitive-clip filter and availability all
    /// live in the facade; only these strings are macOS's own.
    func askClipboard(_ question: String) async -> ClipboardAnswer? {
        switch await intelligenceFacade.ask(
            question, store: fullStore, useSemantic: intelligence.semanticSearch,
            excluding: pendingDeletionIDs)
        {
        case .unavailable:
            return nil
        case .noMatch:
            return ClipboardAnswer(
                answer: String(localized: "Nothing in your clipboard matches that."), sources: [])
        case .failed(let safe):
            return ClipboardAnswer(
                answer: String(localized: "Couldn’t answer that — try again."), sources: safe)
        case .answered(let text, let safe):
            return ClipboardAnswer(answer: text, sources: safe)
        }
    }

    /// Pastes arbitrary text (a Smart Paste or filled-snippet result) into the
    /// frontmost app via the same paste-back path as a normal paste. Text derived
    /// from a clip passes its `sourceID` so a real paste stamps the clip's paste
    /// time, and the `parts` of a merged clip it holds, checked one by one too.
    /// Text that took a while to prepare passes the app it was asked for in, as
    /// `onlyInto`, and is not pasted into another one.
    @discardableResult
    func pasteText(
        _ text: String, parts: [String], sourceID: UUID? = nil, onlyInto target: String? = nil
    ) -> Task<Void, Never> {
        let intendedTarget = target ?? currentReuseTargetBundleID()
        let isConcealed = ([text] + parts).contains(where: shouldConcealText)
        return Task {
            let delivery = await pasteBackWorkflow(concealed: isConcealed).deliver(
                .text(text),
                asPlainText: false,
                intendedTarget: intendedTarget,
                onlyIntoIntended: target != nil,
                recordReuse: { confirmedTarget in
                    await recordSuccessfulReuse(
                        .smartPaste, items: [], itemCount: 1, targetBundleID: confirmedTarget)
                })
            guard let sourceID, delivery.stampsPasteTime else { return }
            await reuseController.recordDerivedPaste(of: sourceID)
        }
    }

    func cyclicPaste() {
        guard let item = reuseController.nextCyclicItem() else { return }
        paste(item)
    }

    // MARK: - Paste stack (local; cross-device rides sync)

    /// Queue entries (each with a stable id independent of the clip), so the UI
    /// can render and address duplicates without ClipItem.id collisions.
    var pasteStackEntries: [PasteStack.Entry] { reuseController.pasteStackEntries }
    /// The queue with its run cursor ("3 of 5").
    var pasteStack: PasteStack { reuseController.pasteStack }
    /// Entries still waiting, next first.
    var pasteStackWaiting: [ClipItem] { Array(pasteStack.items.dropFirst(pasteStack.cursor)) }

    func pushToStack(_ item: ClipItem) {
        pushToStack([item])
    }

    func pushToStack(_ items: [ClipItem]) {
        guard !items.isEmpty else { return }
        reuseController.pushToStack(items)
        toasts.show(GanchoToast(message: "Added to paste stack"))
        restartStackIdleTimer()
    }

    func clearStack() {
        reuseController.clearStack()
        refreshStackStrip()
    }

    func removeFromStack(entryID: Int) {
        reuseController.removeFromStack(entryID: entryID)
        refreshStackStrip()
    }

    func moveInStack(fromOffsets source: IndexSet, toOffset destination: Int) {
        reuseController.moveInStack(fromOffsets: source, toOffset: destination)
    }

    func pasteNextFromStack() {
        let store = store
        reuseController.pasteNextFromStack(
            isPendingDeletion: { [weak self] in self?.pendingDeletionIDs.contains($0) ?? true },
            contentExists: { try await store.content(for: $0) != nil },
            deliver: { [weak self] item in
                guard let self else { return }
                guard let item else {
                    refreshStackStrip()
                    return
                }
                paste(item)
                if pasteStackEntries.isEmpty {
                    toasts.show(GanchoToast(message: "Paste stack finished"))
                }
                restartStackIdleTimer()
            })
    }

    func skipInStack() {
        reuseController.skipInStack()
        restartStackIdleTimer()
    }

    func backInStack() {
        reuseController.backInStack()
        restartStackIdleTimer()
    }

    func resetStack() {
        reuseController.resetStack()
        restartStackIdleTimer()
    }

    /// Ends the run: pasted entries leave, waiting ones stay.
    func endStackRun() {
        stackIdleTask?.cancel()
        guard pasteStack.isRunActive else { return }
        reuseController.endStackRun()
        refreshStackStrip()
    }

    private func refreshStackStrip() {
        stackStrip.update(model: self)
    }

    /// A run ends after `PasteStack.idleLimit` without a stack action.
    private func restartStackIdleTimer() {
        refreshStackStrip()
        stackIdleTask?.cancel()
        guard pasteStack.isRunActive else { return }
        stackIdleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(PasteStack.idleLimit))
            guard !Task.isCancelled else { return }
            self?.endStackRun()
        }
    }

    /// Sync-aware delete: when iCloud sync is active, leave a tombstone and
    /// propagate the deletion; otherwise a plain local delete.
    /// Deferred + reversible delete. The clip disappears from the list at once,
    /// but the destructive removal (and the sync tombstone that propagates it to
    /// every device) only commits after the undo window — so a mis-tap never
    /// loses history, and pins/boards/timestamps survive an Undo intact. Quitting
    /// commits it first; after a crash the next launch does.
    func delete(_ item: ClipItem) {
        delete([item])
    }

    /// Deletes one visible-order selection behind one grace timer and exposes
    /// one Undo action for the entire transaction.
    func delete(_ items: [ClipItem]) {
        guard !items.isEmpty else { return }
        let deletedIDs = Set(items.map(\.id))
        copyMerger.didDelete(deletedIDs)
        if let pending = pendingNotSecret, deletedIDs.contains(pending.item.id) {
            cancelPendingNotSecret()
        }
        let transaction = reuseController.delete(
            items,
            performDelete: { [weak self] ids in
                guard let self else { return }
                // The window is closed: the toast can't offer an Undo any more.
                if let shown = undoToast, shown.clipIDs == ids { toasts.dismiss(shown.toast) }
                await commitDeletion(ids)
            })
        let toast = toasts.show(
            GanchoToast(
                message: "Deleted",
                action: .undo { [weak self] in
                    self?.reuseController.undoDeletion(transaction)
                }))
        undoToast = (transaction.clipIDs, toast)
    }

    private func commitDeletion(_ ids: [UUID]) async {
        let outcome = await deletionWorkflow.delete(
            ids: ids,
            store: store,
            syncStore: fullStore,
            engine: syncController.engine,
            // Not `isEnabled`: at launch the sync engine is not configured yet, and
            // a row whose upload was never confirmed would leave no tombstone.
            syncEnabled: syncOptIn.allowsSync,
            cutoffs: deletions.cutoffs)
        reportDeletionFailure(outcome)
        // After the COMMIT, not the intent — an undone delete must
        // keep its Spotlight entry.
        notifyStoreChanged(for: .clips)
    }

    /// Quitting closes every undo window. Sync is stopping too, so its next start
    /// sends the tombstones.
    func commitDeletionsBeforeQuitting() {
        let (workflow, store, fullStore) = (deletionWorkflow, store, fullStore)
        let (syncEnabled, spotlight) = (syncOptIn.allowsSync, spotlight)
        deletions.commitPendingBeforeExit { ids, cutoffs in
            let failed = await workflow.delete(
                ids: ids, store: store, syncStore: fullStore, engine: NoopSyncEngine(),
                syncEnabled: syncEnabled, cutoffs: cutoffs
            ).failedIDs(of: ids)
            await spotlight.remove(ids.filter { !failed.contains($0) })
            return failed
        }
    }

    /// Deletes what an earlier launch hid but did not live to delete. Runs before
    /// sync starts, which then sends the tombstones it finds.
    private func finishInterruptedDeletions() async {
        guard fullStore != nil else { return }
        await deletions.commitInterrupted(
            performDelete: { [weak self] ids in await self?.commitDeletion(ids) },
            didFinish: { [weak self] _ in await self?.refreshRecents() })
    }

    func togglePause() {
        pausedForMenuBarUnavailable = false
        captureLifecycle.toggleCapture()
    }

    /// Stops even under Private Mode: its deadline can end it while the icon is still gone.
    func pauseCaptureForMenuBarUnavailable() {
        // A denied monitor is stopped too, because it resumes by itself.
        guard monitorStatus != .stopped else { return }
        pausedForMenuBarUnavailable = true
        captureLifecycle.stopCapture()
    }

    func resumeCaptureIfPausedForMenuBarUnavailable() {
        let shouldRestart = MenuBarCapturePolicy.shouldRestartMonitorAfterRestore(
            pausedForMenuBarUnavailable: pausedForMenuBarUnavailable,
            isDeniedByPrivacySettings: monitorStatus == .deniedByPrivacySettings)
        pausedForMenuBarUnavailable = false
        guard shouldRestart else { return }
        captureLifecycle.startCapture()
    }

    func togglePrivateMode() {
        captureLifecycle.togglePrivateMode()
        if preferences.isPrivateModePaused { copyMerger.reset() }
    }

    func ignoreNextCopy() {
        captureLifecycle.ignoreNextCopy()
    }

    /// Generates the shareable "Wrapped" stats card and saves it (on-device).
    /// Exposed so a Settings button can reach it, not just the menu-bar command.
    func exportWrapped() {
        Task {
            let stats = await WrappedStats.gather(model: self)
            WrappedExporter.savePNG(stats: stats)
        }
    }

    // MARK: - Purchases

    /// Applies a tier from StoreKit and releases any archived clips when the
    /// user becomes Pro (free-tier archiving is reversible — no data hostage).
    private func applyTier(_ newTier: UserTier) {
        tierGeneration += 1
        tier = newTier
        #if GANCHO_DIRECT_DOWNLOAD
            syncLicenseState()
        #endif
        configureSync()
        guard let grdbForEngines else { return }
        Task {
            _ = try? await TierEnforcement(store: grdbForEngines).enforce(tier: newTier)
            await refreshRecents()
            notifyStoreChanged(for: .clips)
        }
    }

    // MARK: - Sync

    /// Pull the latest from iCloud (and push anything pending). Called when the
    /// panel opens, so a clip captured on another device shows up without an app
    /// restart — the engine only fetches on `start()`, and a menu-bar agent gets
    /// no push to fetch on. The refresh-on-settle in `applySyncStatus` updates
    /// the panel once the fetch lands. A no-op when sync is off.
    func syncNow() {
        syncController.syncNow()
    }

    /// Drop the persisted CKSyncEngine state and re-arm sync, so it re-fetches
    /// every zone from scratch. Fixes a device whose change token drifted ahead
    /// of what it actually stored — older records never re-arrive on an
    /// incremental fetch. Local rows are kept; remote records re-upsert.
    func resetSyncAndRepull() {
        syncController.reset(tier: tier, optIn: syncOptIn)
    }

    /// Applies a status from the engine: updates the indicator and logs a
    /// metadata-only milestone (synced/paused/failed) to the Privacy Center.
    private func applySyncStatus(_ status: SyncStatus) {
        let wasSyncing = syncStatus == .syncing
        let wasFailed: Bool = { if case .failed = syncStatus { true } else { false } }()
        syncStatus = status
        if let event = Self.syncEvent(for: status) {
            privacyEvents.record(sync: event)
        }
        // Edge-triggered: log a failure to the support trail once per failure,
        // not on every re-emit while it stays failed. The detailed, localized
        // cause already shows in the iCloud-sync section, so keep this line
        // fixed and user-friendly rather than leaking the raw enum case name.
        if case .failed = status, !wasFailed {
            diagnostics.record(
                String(localized: "Sync"), String(localized: "iCloud sync failed."))
        }
        // A finished fetch may have pulled new clips/boards from iCloud — refresh
        // so the panel and Library reflect them without a manual reopen.
        if wasSyncing, status != .syncing {
            Task {
                await refreshRecents()
                await refreshBoards()
                storeChanges.post(Set(StoreChange.allCases))
            }
        }
    }

    private static func syncEvent(for status: SyncStatus) -> SyncActivityEvent? {
        switch status {
        case .idle, .syncing, .pending: nil
        case .upToDate: SyncActivityEvent(kind: .synced)
        case .paused(let cause): SyncActivityEvent(kind: .paused, cause: cause)
        case .failed(let cause): SyncActivityEvent(kind: .failed, cause: cause)
        }
    }

    /// User-triggered sync (the Privacy Center "Force sync" button).
    func forceSync() {
        Task { await syncController.forceSync() }
    }

    // MARK: - Local MCP server

    /// Turns local agent access on/off. Persisting OFF leaves the `gancho mcp`
    /// server running for connected clients but serving zero tools.
    func setMCPEnabled(_ enabled: Bool) {
        updateMCPConfig { $0.isEnabled = enabled }
    }

    @discardableResult
    func createMCPGrant(
        clientName: String,
        scope: MCPAccessScope,
        accessMode: MCPAccessMode,
        board: Pinboard,
        timeScope: MCPTimeScope,
        expiresAt: Date?
    ) -> MCPClientGrant {
        let contextName = "\(board.name) · \(timeScope.rawValue)"
        let grant = MCPClientGrant(
            clientName: String(
                clientName.trimmingCharacters(in: .whitespacesAndNewlines)
                    .prefix(MCPClientGrant.maximumClientNameLength)),
            scope: scope,
            accessMode: accessMode,
            contextPack: MCPContextPack(
                name: contextName,
                boardID: board.id,
                boardName: board.name,
                timeScope: timeScope),
            expiresAt: expiresAt)
        updateMCPConfig {
            $0.isEnabled = true
            $0.grants.append(grant)
        }
        return grant
    }

    /// Approves a client and adds Gancho to its configuration file, when it has one.
    func connectMCPClient(
        _ connection: MCPClientConnection
    ) throws -> MCPClientConnection.Result {
        let result = try connection.connect(
            configURL: mcpClientConfigURL(for: connection.client),
            command: Self.bundledCLI.path,
            storeDirectory: mcpConfigDirectory)
        mcpConfig = result.config
        removeUnservedReviewedImages()
        return result
    }

    /// The client's config file, honoring the debug override only on a temp store.
    func mcpClientConfigURL(for client: MCPClientKind) -> URL? {
        client.configURL(homeDirectory: Self.mcpClientHomeDirectory())
    }

    private static func mcpClientHomeDirectory() -> URL {
        #if DEBUG
            let arguments = CommandLine.arguments
            if arguments.contains("-use-temp-durable-store"),
                let index = arguments.firstIndex(of: "-mcp-client-home"),
                arguments.indices.contains(index + 1)
            {
                let value = arguments[index + 1]
                if !value.isEmpty, !value.hasPrefix("-") {
                    return URL(fileURLWithPath: value, isDirectory: true)
                }
            }
        #endif
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }

    /// What ``connectMCPClient(_:)`` would add, with a placeholder for the grant.
    func previewMCPEntry() -> MCPClientEntry {
        MCPClientEntry(
            command: Self.bundledCLI.path, grant: "…", storeDirectory: mcpConfigDirectory)
    }

    private static var bundledCLI: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/gancho-cli")
    }

    func createSelectedContextGrant(
        _ context: PreparedSelectedContext, clientName: String
    ) throws -> MCPClientGrant {
        guard !preferences.isPrivateModePaused,
            pendingDeletionIDs.isDisjoint(with: context.manifest.orderedIDs)
        else { throw SelectedContextError.incompatibleSelection }
        let grant = try SelectedContextDelivery.grant(for: context, clientName: clientName)
        if !context.reviewedImages.isEmpty {
            guard let images = reviewedImageStore else {
                throw SelectedContextError.incompatibleSelection
            }
            for derivative in context.reviewedImages.values {
                try images.saveReviewedImage(derivative)
            }
        }
        do {
            mcpConfig = try MCPServerConfig.update(in: mcpConfigDirectory) { config in
                config.isEnabled = true
                config.grants.append(grant)
            }
        } catch {
            // No grant references the pixels just stored; do not leave them behind.
            removeUnservedReviewedImages()
            throw error
        }
        removeUnservedReviewedImages()
        return grant
    }

    /// Reviewed pixels outlive their grant only until the next sweep: revoke,
    /// a new grant, or launch maintenance.
    func removeUnservedReviewedImages() {
        reviewedImageStore?.removeReviewedImages(except: mcpConfig.liveReviewedImages())
    }

    /// True once the revocation is saved.
    @discardableResult
    func revokeMCPGrant(id: UUID) -> Bool {
        let saved = updateMCPConfig { config in
            guard let index = config.grants.firstIndex(where: { $0.id == id }) else { return }
            config.grants[index].revokedAt = .now
        }
        removeUnservedReviewedImages()
        return saved && mcpConfig.grants.first { $0.id == id }?.revokedAt != nil
    }

    /// Keeps the grant's id, so the client's configuration still works.
    func renewMCPGrant(id: UUID, for lifetime: TimeInterval) {
        updateMCPConfig { config in
            guard let index = config.grants.firstIndex(where: { $0.id == id && $0.canRenew })
            else { return }
            config.grants[index].expiresAt = .now.addingTimeInterval(lifetime)
        }
    }

    @discardableResult
    private func updateMCPConfig(_ mutate: (inout MCPServerConfig) -> Void) -> Bool {
        do {
            mcpConfig = try MCPServerConfig.update(in: mcpConfigDirectory, mutate)
            return true
        } catch {
            // A failed save leaves the in-memory config untouched, so the row
            // simply does not change state. Without a toast that is
            // indistinguishable from "the click never landed" — the exact
            // ambiguity that makes a revoke look like it worked when it did
            // not.
            toasts.show(
                GanchoToast(
                    message: "Couldn’t save local agent access settings.", style: .warning))
            diagnostics.record(
                String(localized: "MCP Access"),
                String(localized: "Couldn’t save local agent access settings."))
            return false
        }
    }

    /// Recent MCP/CLI accesses for the Privacy Center (metadata only).
    func recentMCPAccesses(limit: Int = 20) async -> [MCPAccessEvent] {
        guard let grdbForEngines else { return [] }
        return (try? await grdbForEngines.recentMCPAccesses(limit: limit)) ?? []
    }

    func buyPlan(_ plan: ProProduct.Plan) {
        Task {
            do {
                // A purchase shows through the tier. Of the rest, only a cancel is
                // silent: a product that would not load or a transaction StoreKit
                // could not verify must not look like one.
                switch try await purchases.purchase(plan) {
                case .entitled, .cancelled:
                    break
                case .pending:
                    toasts.show(
                        GanchoToast(
                            message: "Your purchase is waiting for approval.", style: .pending))
                case .failed:
                    toasts.show(
                        GanchoToast(message: "Couldn’t complete the purchase.", style: .warning))
                }
            } catch {
                toasts.show(
                    GanchoToast(message: "Couldn’t complete the purchase.", style: .warning))
            }
        }
    }

    func restorePurchases() {
        Task {
            do {
                _ = try await purchases.restorePurchases()
            } catch {
                // "Nothing to restore" and "the request failed" are different
                // answers; only the second is worth interrupting for.
                toasts.show(
                    GanchoToast(message: "Couldn’t restore purchases.", style: .warning))
            }
        }
    }

    #if GANCHO_DIRECT_DOWNLOAD
        /// What the stored Polar activation is worth right now, so the
        /// paywall can tell "never bought" apart from "bought, but not confirmed
        /// lately" and offer the right way forward. Stored so SwiftUI observes
        /// transitions (e.g. `.lapsed` → `.none` when `tier` stays `.free`).
        private(set) var licenseEntitlement: LicenseEntitlement = .none

        /// Anonymous activation label stored for this Mac (`"Gancho Mac · XXXX"`).
        /// Stored so SwiftUI observes updates without hitting Keychain on every render.
        private(set) var licenseInstanceName: String?

        /// True when the stored activation was issued by a previous provider
        /// and can be migrated to a new key without losing Pro in the meantime.
        /// Stored so SwiftUI observes transitions without hitting Keychain on
        /// every view evaluation.
        private(set) var needsLicenseMigration = false
        /// True in a build without Polar identifiers that holds a Polar license.
        private(set) var holdsUnverifiableLicense = false

        private func syncLicenseState() {
            let license = purchases as? LicenseKeyPurchaseHandler
            licenseEntitlement = license?.entitlement ?? .none
            needsLicenseMigration = license?.needsMigration ?? false
            holdsUnverifiableLicense = license?.holdsUnverifiableLicense ?? false
            licenseInstanceName = license?.activatedInstanceName
        }

        /// Asks Polar again right now, regardless of the schedule — the
        /// "check again" the paywall offers a lapsed license.
        func recheckLicense() async {
            guard let license = purchases as? LicenseKeyPurchaseHandler else { return }
            applyTier(await license.recheckNow())
        }

        /// Releases this Mac's activation slot so the license can move.
        @discardableResult
        func deactivateLicense() async -> LicenseActivationResult {
            guard let license = purchases as? LicenseKeyPurchaseHandler else {
                return .notLicensable
            }
            let result = await license.deactivate()
            applyTier(await purchases.currentTier())
            return result
        }
    #endif

    /// Activates a direct-download Polar license key. Reports the
    /// distinguishable outcome (activated / wrong key / no network / not
    /// licensable) so the paywall can guide the user instead of dead-ending
    /// every failure on one message. The tier is reconciled from the persisted
    /// activation record either way.
    func activateLicense(_ licenseKey: String) async -> LicenseActivationResult {
        let result = await purchases.activateResult(licenseKey: licenseKey)
        applyTier(await purchases.currentTier())
        return result
    }

    @MainActor
    private static func makePurchaseHandler() -> any PurchaseHandling {
        #if GANCHO_DIRECT_DOWNLOAD
            return LicenseKeyPurchaseHandler(
                store: KeychainLicenseTokenStore(),
                activation: LicenseActivationService(
                    validator: PolarValidator(
                        transport: { try await licenseURLSession.data(for: $0) })))
        #else
            return StoreKitPurchaseHandler()
        #endif
    }

    /// License requests never need the shared session's cache, cookies, or
    /// open-ended connectivity waiting. A short-lived failure stays a network
    /// outcome and lets the entitlement policy preserve the offline grace
    /// window rather than stranding app launch behind a request.
    private static let licenseURLSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    // MARK: - Pins & boards

    private(set) var boards: [Pinboard] = []

    /// Persists a user-authored title and schedules sync only after the durable
    /// write succeeds. The view owns draft/error presentation.
    func updateClipTitle(_ item: ClipItem, title: String) async -> Bool {
        guard let fullStore else { return false }
        switch await editingController.updateTitle(
            item, title: title, store: fullStore, engine: syncController.engine)
        {
        case .saved:
            await refreshRecents()
            // The donated title/preview may have just changed.
            notifyStoreChanged(for: .clips)
            return true
        case .unchanged:
            return true
        case .emptyContent, .notEditable:
            return false
        case .clipUnavailable:
            await refreshRecents()
            notifyStoreChanged(for: .clips)
            return false
        case .failed:
            diagnostics.record(
                String(localized: "Editing"), String(localized: "Couldn’t save the title."))
            return false
        }
    }

    /// Persists an explicit text-body edit, refreshes visible metadata after a
    /// successful durable write, and never logs the user-authored content.
    func updateClipText(_ item: ClipItem, text: String) async -> Bool {
        guard let fullStore else { return false }
        switch await editingController.updateText(
            item, text: text, store: fullStore, engine: syncController.engine)
        {
        case .saved:
            await refreshRecents()
            // The donated title/preview may have just changed.
            notifyStoreChanged(for: .clips)
            return true
        case .unchanged:
            return true
        case .emptyContent, .notEditable:
            return false
        case .clipUnavailable:
            await refreshRecents()
            notifyStoreChanged(for: .clips)
            return false
        case .failed:
            diagnostics.record(
                String(localized: "Editing"), String(localized: "Couldn’t save the content."))
            return false
        }
    }

    /// Identifies the first matched category and remaining count (content-free).
    func detectedSecretSummary(
        for item: ClipItem
    ) async -> ClipSecretDemotionController.DetectedSummary? {
        guard let fullStore else { return nil }
        return await secretDemotionController.detectedSummary(
            for: item, policy: intelligence.secretDetection, store: fullStore)
    }

    func cancelPendingNotSecret() {
        notSecretRequestToken = UUID()
        pendingNotSecret = nil
    }

    /// Loads content-free finding groups before opening the dialog or checklist sheet.
    func beginNotSecretFlow(_ item: ClipItem) {
        guard let fullStore, secretRevealAllowed, !pendingDeletionIDs.contains(item.id) else {
            cancelPendingNotSecret()
            return
        }
        retrySecretExceptionKeyIfLocked()
        let requestID = UUID()
        notSecretRequestToken = requestID
        Task { @MainActor in
            let result = await secretDemotionController.findingSummaries(
                for: item, policy: intelligence.secretDetection, store: fullStore)
            guard notSecretRequestToken == requestID else { return }
            guard secretRevealAllowed, !pendingDeletionIDs.contains(item.id) else {
                cancelPendingNotSecret()
                return
            }
            switch result {
            case .loaded(let summaries, let contentHash):
                pendingNotSecret = PendingNotSecret(
                    item: item,
                    summaries: summaries,
                    contentHash: contentHash)
            case .unavailable:
                cancelPendingNotSecret()
                diagnostics.record(
                    String(localized: "Secrets"),
                    String(localized: "Couldn’t update this clip."))
            }
        }
    }

    /// Applies a scoped "Not a secret" selection and returns the outcome so the
    /// sheet can surface inline errors or reload on concurrent drift.
    @discardableResult
    func markNotSecret(
        _ item: ClipItem,
        selectedGroupIDs: Set<String>,
        expectedContentHash: String
    ) async -> ClipSecretDemotionController.Outcome {
        guard let fullStore, secretRevealAllowed, !pendingDeletionIDs.contains(item.id) else {
            clearPendingNotSecretIfMatching(item.id)
            return .clipUnavailable
        }
        retrySecretExceptionKeyIfLocked()
        let outcome = await secretDemotionController.markNotSecret(
            item,
            selectedGroupIDs: selectedGroupIDs,
            expectedContentHash: expectedContentHash,
            policy: intelligence.secretDetection,
            store: fullStore,
            syncEngine: syncController.engine)
        await handleNotSecretOutcome(outcome, for: item)
        return outcome
    }

    private func handleNotSecretOutcome(
        _ outcome: ClipSecretDemotionController.Outcome, for item: ClipItem
    ) async {
        switch outcome {
        case .demoted(let updated, let content, let exception):
            // The demotion is committed, so an Undo of a delete restores it.
            if let exception { intelligence.secretDetection.allow(exception) }
            copier.cancelExternalSecretClear(of: updated.id)
            clearPendingNotSecretIfMatching(item.id)
            await refreshRecents()
            notifyStoreChanged(for: .clips)
            guard !pendingDeletionIDs.contains(updated.id) else { return }
            let config = ingestionConfiguration()
            let enrichment = ingestionCoordinator.enrichmentOutcome(
                for: updated, content: content, configuration: config)
            enrich(enrichment)
        case .partiallyAllowed(let exception, let remainingCount):
            intelligence.secretDetection.allow(exception)
            clearPendingNotSecretIfMatching(item.id)
            let message: LocalizedStringResource =
                remainingCount == 1
                ? "Allowed — 1 finding still protects this clip."
                : "Allowed — \(remainingCount) findings still protect this clip."
            toasts.show(GanchoToast(message: message, style: .success))
        case .requiresFullClipSelection, .keyUnavailableForPartialAllow, .noSelection:
            break
        case .findingsChanged:
            beginNotSecretFlow(item)
        case .alreadyNotSensitive:
            clearPendingNotSecretIfMatching(item.id)
            await refreshRecents()
        case .clipUnavailable:
            clearPendingNotSecretIfMatching(item.id)
            await refreshRecents()
            notifyStoreChanged(for: .clips)
        case .failed:
            clearPendingNotSecretIfMatching(item.id)
            diagnostics.record(
                String(localized: "Secrets"),
                String(localized: "Couldn’t update this clip."))
        }
    }

    private func clearPendingNotSecretIfMatching(_ clipID: UUID) {
        if pendingNotSecret?.item.id == clipID { cancelPendingNotSecret() }
    }

    /// "Mark as secret": masks the clip again, retracts it from iCloud, and
    /// forgets the exception it created.
    func markSecret(_ item: ClipItem) {
        guard let fullStore, !pendingDeletionIDs.contains(item.id) else { return }
        Task { @MainActor in
            switch await secretDemotionController.markSecret(
                item,
                policy: intelligence.secretDetection,
                store: fullStore,
                syncEngine: syncController.engine,
                sensitiveLifetime: retentionPolicy.sensitiveLifetime)
            {
            case .marked(let updated, let text):
                intelligence.secretDetection.revoke(clipID: updated.id, fullText: text)
                detachedPeekWindows.close(clipID: updated.id)
                await refreshRecents()
                notifyStoreChanged(for: .clips)
            case .alreadySensitive:
                intelligence.secretDetection.revoke(clipID: item.id, fullText: nil)
                await refreshRecents()
            case .clipUnavailable:
                await refreshRecents()
                notifyStoreChanged(for: .clips)
            case .failed:
                diagnostics.record(
                    String(localized: "Secrets"),
                    String(localized: "Couldn’t update this clip."))
            }
        }
    }

    /// Whether "Mark as secret" applies: a clip demoted on this device.
    func canMarkSecret(_ item: ClipItem) -> Bool {
        !item.isSensitive && item.kind != .image
            && intelligence.secretDetection.wasDemoted(clipID: item.id)
    }

    private static func loadSecretExceptionKey() -> SecretExceptionKeyStore.KeyLoad {
        #if DEBUG
            // UI tests run ad-hoc signed rebuilds on throwaway defaults; a Keychain
            // item would prompt for access after every rebuild.
            if CommandLine.arguments.contains("-ui-test-defaults-suite") {
                return SecretExceptionKey.random().map { .loaded($0) } ?? .unavailable
            }
        #endif
        return SecretExceptionKeyStore.platformDefault.loadKey()
    }

    /// A Keychain locked at launch is asked again; a denied or broken one is not.
    private func retrySecretExceptionKeyIfLocked() {
        guard secretExceptionKeyLoad == .locked else { return }
        secretExceptionKeyLoad = SecretExceptionKeyStore.platformDefault.loadKey()
        if let key = secretExceptionKeyLoad.key { intelligence.secretDetection.exceptionKey = key }
    }

    func clearSecretExceptions() {
        intelligence.secretDetection.clearExceptions()
    }

    /// Content-free note when a delete did not fully land. `refreshRecents`
    /// (via the deletion coordinator's `didFinish`) puts the surviving row
    /// back on screen, so the user sees the clip return; this says why.
    func reportDeletionFailure(_ outcome: ClipDeletionWorkflow.Outcome) {
        switch outcome {
        case .deleted:
            return
        case .partial, .failed:
            diagnostics.record(
                String(localized: "History"),
                String(localized: "Couldn’t delete every clip — the ones that remain were kept."))
        }
    }

    private func recordBoardFailure(_ message: String.LocalizationValue) {
        diagnostics.record(String(localized: "Boards"), String(localized: message))
    }

    func togglePin(_ item: ClipItem) {
        guard let fullStore else { return }
        Task {
            switch await curationController.togglePin(
                item, tier: tier, store: fullStore, engine: syncController.engine,
                deletions: deletions)
            {
            case .pinned:
                toasts.show(GanchoToast(message: "Pinned"))
                await refreshRecents()
                notifyStoreChanged()
            case .unpinned:
                toasts.show(GanchoToast(message: "Unpinned"))
                await refreshRecents()
                notifyStoreChanged()
            case .alreadyPinned, .alreadyUnpinned, .clipUnavailable:
                // Reconcile a stale row snapshot without claiming a mutation.
                await refreshRecents()
                notifyStoreChanged()
            case .freeLimitReached:
                paywallWindow.show(trigger: .freeLimitReached, model: self)
            case .failed:
                diagnostics.record(
                    String(localized: "Pins"), String(localized: "Couldn’t update the pin."))
            }
        }
    }

    /// The signature gesture: clip → permanent snippet (⌘S in the panel).
    func promoteToSnippet(_ item: ClipItem) {
        guard let fullStore else { return }
        Task {
            switch await curationController.promoteToSnippet(
                item, tier: tier, store: fullStore, deletions: deletions)
            {
            case .promoted:
                toasts.show(GanchoToast(message: "Saved as snippet"))
                await refreshRecents()
                notifyStoreChanged()
            case .freeLimitReached:
                paywallWindow.show(trigger: .freeLimitReached, model: self)
            case .clipUnavailable:
                await refreshRecents()
                notifyStoreChanged()
            case .failed:
                diagnostics.record(
                    String(localized: "Snippets"), String(localized: "Couldn’t save the snippet."))
            }
        }
    }

    /// Publishes a content-free event after a mutation or authoritative reconciliation. The Library
    /// refreshes its visible scope and Spotlight reconciles the curated set;
    /// each subscriber coalesces bursts independently.
    func notifyStoreChanged(for change: StoreChange = .curation) {
        storeChanges.post(change)
    }

    func refreshBoards() async {
        guard let fullStore else { return }
        boards = (try? await fullStore.pinboards()) ?? []
        notchShelf.boardsChanged()
    }

    func assign(_ item: ClipItem, toBoard board: Pinboard) {
        assign([item], toBoard: board)
    }

    /// Files the clips and names the board in a toast whose Undo (or ⌘Z)
    /// takes them back out, instead of making the user hunt through the menu.
    func assign(_ items: [ClipItem], toBoard board: Pinboard) {
        Task { [weak self] in
            guard let self else { return }
            var memberships: [UUID: Set<UUID>] = [:]
            for item in items { memberships[item.id] = await boardMembership(for: item) }
            let added = BoardDrop.newlyFiled(items, memberships: memberships, board: board.id)
            guard !added.isEmpty else {
                toasts.show(GanchoToast(message: "Already in \(board.displayName)"))
                return
            }
            guard await setBoardMembership(added, board: board, member: true) else { return }
            showAddedToast(added, board: board)
        }
    }

    func showAddedToast(_ items: [ClipItem], board: Pinboard) {
        toasts.show(
            GanchoToast(
                message: "Added to \(board.displayName)",
                action: .undo { [weak self] in
                    self?.unassign(items, fromBoard: board)
                }))
    }

    func unassign(_ item: ClipItem, fromBoard board: Pinboard) {
        unassign([item], fromBoard: board)
    }

    func unassign(_ items: [ClipItem], fromBoard board: Pinboard) {
        Task {
            _ = await setBoardMembership(items, board: board, member: false)
        }
    }

    func removeFromAllBoards(_ item: ClipItem) {
        guard let fullStore else { return }
        Task {
            let outcome = await BoardsController().removeFromAllBoards(
                item, store: fullStore, engine: syncController.engine)
            guard outcome == .changed else {
                if outcome == .failed {
                    recordBoardFailure("Couldn’t remove the clip from its boards.")
                }
                return
            }
            await refreshRecents()
            notifyStoreChanged(for: .boards)
        }
    }

    /// Suggest the board this clip probably belongs to. The toggle, the
    /// sensitive-clip rule and the vote all live in the facade so iOS cannot
    /// answer this differently.
    func suggestedBoard(for item: ClipItem) async -> Pinboard? {
        await intelligenceFacade.suggestedBoard(
            for: item, store: fullStore, autoBoardEnabled: intelligence.autoBoard)
    }

    /// Creates a board and, when `assigning` is set, files that clip into it —
    /// the per-clip "Add to board → New board…" path expects the clip to land in
    /// the board it just named.
    @discardableResult
    func createBoard(
        named name: String, assigning item: ClipItem? = nil
    ) async -> BoardsController.BoardCreateOutcome {
        guard let fullStore else { return .failed }
        let outcome = await BoardsController().createBoard(
            name: name, filing: item, store: fullStore, engine: syncController.engine,
            isPro: tier == .pro,
            onFreeLimit: { self.paywallWindow.show(trigger: .freeLimitReached, model: self) },
            onAssigned: {})
        if outcome == .failed {
            recordBoardFailure("Couldn’t create the board.")
        } else if item != nil, case .created(_, filedClip: false) = outcome {
            recordBoardFailure("The board was created, but the clip couldn’t be added.")
        }
        guard outcome != .blocked else { return outcome }
        await refreshBoards()
        if case .created(let boardID, filedClip: true) = outcome {
            lastAssignedBoardID = boardID
            // Named as stored (trimmed), with the same Undo as any other assign.
            if let item, let board = boards.first(where: { $0.id == boardID }) {
                showAddedToast([item], board: board)
            }
        }
        if item != nil { await refreshRecents() }
        if case .created = outcome { notifyStoreChanged(for: .boards) }
        return outcome
    }

    /// Rename / delete are no-ops on the built-in Favorites board, so the UI
    /// only needs to hide the affordances.
    /// `async` so a caller can act on the result instead of guessing when the
    /// write lands. It used to kick its own `Task` and return immediately,
    /// which left views sleeping a fixed 140 ms and hoping — too long on a fast
    /// write, and simply wrong on a slow one.
    @discardableResult
    func renameBoard(_ board: Pinboard, name: String) async -> Bool {
        guard let fullStore else { return false }
        let outcome = await BoardsController().renameBoard(
            board, name: name, store: fullStore, engine: syncController.engine)
        if outcome == .failed {
            recordBoardFailure("Couldn’t rename the board.")
        }
        await refreshBoards()
        if outcome == .changed { notifyStoreChanged(for: .boards) }
        return outcome == .changed
    }

    @discardableResult
    func updateBoardIdentity(_ board: Pinboard, colorHex: String?, emoji: String?) async -> Bool {
        guard let fullStore else { return false }
        let outcome = await BoardsController().updateBoardIdentity(
            board, colorHex: colorHex, emoji: emoji, store: fullStore,
            engine: syncController.engine)
        if outcome == .failed {
            recordBoardFailure("Couldn’t update the board appearance.")
        }
        await refreshBoards()
        if outcome == .changed { notifyStoreChanged(for: .boards) }
        return outcome != .failed
    }

    /// `async` for the same reason as ``renameBoard(_:name:)``, and the return
    /// matters here: a view that moves the sidebar selection off a board should
    /// only do so once the board is actually gone.
    @discardableResult
    func deleteBoard(_ board: Pinboard) async -> Bool {
        guard let fullStore else { return false }
        let outcome = await BoardsController().deleteBoard(
            board, store: fullStore, engine: syncController.engine,
            syncEnabled: syncController.isEnabled)
        if outcome == .failed {
            recordBoardFailure("Couldn’t delete the board.")
        }
        await refreshBoards()
        await refreshRecents()
        if outcome == .changed { notifyStoreChanged(for: .boards) }
        return outcome == .changed
    }

    /// The boards a clip belongs to — drives the peek's board menu checkmarks.
    func boardMembership(for item: ClipItem) async -> Set<UUID> {
        guard let fullStore else { return [] }
        return (try? await fullStore.boardIDs(forClip: item.id)) ?? []
    }

    /// Totals for the panel's scope chips; nil counts while the store can't answer.
    func scopeCounts() async -> PanelScopeCounts {
        let counter: (any ScopeCountProviding)? = fullStore ?? (store as? any ScopeCountProviding)
        guard let counter,
            let snapshot = try? await counter.scopeCounts(excluding: pendingDeletionIDs)
        else { return PanelScopeCounts() }
        var counts = PanelScopeCounts(
            total: snapshot.total, kinds: snapshot.kinds, kindsByBoard: snapshot.kindsByBoard)
        for board in boards { counts.boards[board.id] = snapshot.boards[board.id] ?? 0 }
        return counts
    }

    /// The peek's sync chip: nil while sync is off, for a secret (it stays on
    /// this device) or when the store can't answer.
    func uploadState(for item: ClipItem) async -> ClipUploadState? {
        guard syncController.isEnabled, let fullStore else { return nil }
        return try? await fullStore.uploadState(id: item.id)
    }

    /// Boards shared by every selected clip. The picker uses this intersection
    /// for one unambiguous checkmark in a mixed batch.
    func commonBoardMembership(for items: [ClipItem]) async -> Set<UUID> {
        guard let first = items.first else { return [] }
        var common = await boardMembership(for: first)
        for item in items.dropFirst() {
            guard !common.isEmpty else { break }
            common.formIntersection(await boardMembership(for: item))
        }
        return common
    }

    /// Add or remove a clip from one board (the peek's per-board toggle and the
    /// ⌘B picker). Remembers the board so ⇧⌘B can repeat it on the next clip.
    @discardableResult
    func setBoardMembership(_ item: ClipItem, board: Pinboard, member: Bool) async -> Bool {
        await setBoardMembership([item], board: board, member: member)
    }

    /// Applies one board membership choice to the selected clips atomically and
    /// refreshes presentation once after the durable transaction completes.
    @discardableResult
    func setBoardMembership(_ items: [ClipItem], board: Pinboard, member: Bool) async -> Bool {
        guard let fullStore else { return false }
        guard !items.isEmpty else { return false }
        let succeeded = await BoardsController().setBoardMembership(
            items, board: board, member: member, store: fullStore,
            engine: syncController.engine)
        guard succeeded else {
            recordBoardFailure(
                member
                    ? "Couldn’t add every clip to the board."
                    : "Couldn’t remove every clip from the board.")
            await refreshRecents()
            return false
        }
        // Starring a clip shouldn't retarget ⇧⌘B away from the board in use.
        if member, !board.isSystem { lastAssignedBoardID = board.id }
        await refreshRecents()
        notifyStoreChanged(for: .boards)
        return true
    }

    /// The last board a clip was filed into, for the ⇧⌘B "repeat" shortcut.
    /// Persisted (UserDefaults) so it survives relaunch, like the panel position.
    var lastAssignedBoardID: UUID? {
        get { defaults.string(forKey: "last-assigned-board").flatMap(UUID.init) }
        set { defaults.set(newValue?.uuidString, forKey: "last-assigned-board") }
    }

    /// The Library's Grid / List choice, kept across launches.
    var libraryLayout: LibraryLayout {
        get {
            defaults.string(forKey: LibraryLayout.defaultsKey).flatMap(LibraryLayout.init)
                ?? .grid
        }
        set { defaults.set(newValue.rawValue, forKey: LibraryLayout.defaultsKey) }
    }

    /// ⇧⌘B: file the clip into the last board used, so curating many clips into
    /// the same board is one keystroke each. A no-op (with a nudge) when there is
    /// no remembered board or it has since been deleted.
    func assignToLastBoard(_ item: ClipItem) {
        assignToLastBoard([item])
    }

    func assignToLastBoard(_ items: [ClipItem]) {
        guard let id = lastAssignedBoardID, let board = boards.first(where: { $0.id == id }) else {
            toasts.show(GanchoToast(message: "Pick a board with ⌘B first"))
            return
        }
        assign(items, toBoard: board)
    }

    // MARK: - Denylist & settings portability

    /// Bumped on every denylist mutation. The list itself lives inside the
    /// non-observable monitor, so the computed properties below read this
    /// stored value to give SwiftUI something to track — without it, a remove
    /// wouldn't refresh the Settings list until an unrelated state change.
    private(set) var denylistRevision = 0

    /// The apps the user excluded on top of the built-in list, sorted for a
    /// stable Settings order. Never a built-in app: `SourceAppDenylist` keeps
    /// the two disjoint, so each exclusion has one control.
    var userDenylistEntries: [String] {
        _ = denylistRevision
        return monitor.denylist.userBundleIDs.sorted()
    }

    /// Whether a built-in exclusion is currently active (the user has not
    /// switched it off).
    func isSuggestedExclusionActive(_ bundleID: String) -> Bool {
        _ = denylistRevision
        return monitor.denylist.isSuggestionActive(bundleID)
    }

    /// Whether copies from this app are vetoed right now: a user entry or an
    /// active built-in. The running-app picker offers only the rest.
    func isExcludedFromCapture(_ bundleID: String) -> Bool {
        _ = denylistRevision
        return monitor.denylist.contains(bundleID)
    }

    /// Switches one built-in exclusion on or off. Off records the suggestion
    /// as disabled rather than deleting it, so "Restore default exclusions"
    /// can bring it back.
    func setSuggestedExclusion(_ bundleID: String, active: Bool) {
        monitor.denylist.setSuggestion(bundleID, active: active)
        monitor.denylist.save(to: defaults)
        denylistRevision += 1
    }

    /// True when the user re-enabled captures from any built-in exclusion —
    /// gates the Settings "Restore default exclusions" button.
    var hasDisabledDenylistSuggestions: Bool {
        _ = denylistRevision
        return !monitor.denylist.disabledSuggestions.isEmpty
    }

    /// Excludes an app. A built-in app is switched back on rather than listed
    /// twice.
    func addToDenylist(_ bundleID: String) {
        // Trim pasted whitespace/newlines so a manual entry actually matches the
        // frontmost app's bundle id (an untrimmed entry silently never matches).
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        monitor.denylist.add(trimmed)
        monitor.denylist.save(to: defaults)
        denylistRevision += 1
    }

    func removeFromDenylist(_ bundleID: String) {
        monitor.denylist.remove(bundleID)
        monitor.denylist.save(to: defaults)
        denylistRevision += 1
    }

    /// Puts every built-in exclusion back on the denylist (user-added entries
    /// are untouched).
    func restoreDenylistDefaults() {
        monitor.denylist.restoreSuggestions()
        monitor.denylist.save(to: defaults)
        denylistRevision += 1
    }

    /// Preferences only — never clips (reinstall portability).
    func settingsSnapshot() -> SettingsSnapshot {
        SettingsSnapshot(
            retention: retentionPolicy,
            retentionIsDefault: RetentionPolicy.isAutoAssignedDefault(in: defaults),
            capturePreferencesJSON: (try? JSONEncoder().encode(preferences)) ?? Data(),
            appSettings: panelDisplaySettings.appSettings.merging([
                "panel-position": panel.position.rawValue,
                "panel-content-width": String(describing: panel.preferredContentSize.width),
                "panel-content-height": String(describing: panel.preferredContentSize.height),
                "appearance": appearance.rawValue
            ]) { display, _ in display })
    }

    private var panelDisplaySettings: PanelDisplaySettings {
        PanelDisplaySettings(
            textSize: panel.textSize, contentFont: panel.contentFont,
            listDensity: panel.listDensity, movePastedToTop: panel.movePastedToTop)
    }

    func apply(_ snapshot: SettingsSnapshot) {
        retentionPolicy = snapshot.applyRetention(to: defaults)
        if let adopted = preferences.adoptingSettings(fromJSON: snapshot.capturePreferencesJSON) {
            preferences = adopted
        }
        if let raw = snapshot.appSettings["panel-position"],
            let position = PanelPosition(rawValue: raw)
        {
            panel.position = position
        }
        if let raw = snapshot.appSettings["appearance"],
            let value = AppearancePreference(rawValue: raw)
        {
            appearance = value
        }
        let display = panelDisplaySettings.merging(snapshot.appSettings)
        panel.textSize = display.textSize
        panel.contentFont = display.contentFont
        panel.listDensity = display.listDensity
        panel.movePastedToTop = display.movePastedToTop
        if let widthRaw = snapshot.appSettings["panel-content-width"],
            let heightRaw = snapshot.appSettings["panel-content-height"],
            let width = Double(widthRaw), let height = Double(heightRaw)
        {
            panel.resizeContent(to: CGSize(width: width, height: height))
        }
    }

    // MARK: - Retention

    /// Starts the launch pass and the five-minute timer, returning the launch
    /// pass so a UI-test flow can wait for the run it triggered.
    ///
    /// - Parameter seed: a UI-test fixture the launch pass must see; the pass
    ///   waits for it before purging. Nil on every normal launch, which makes
    ///   the wait a no-op and leaves launch behavior unchanged.
    @discardableResult
    private func scheduleRetention(after seed: Task<Void, Never>? = nil) -> Task<Void, Never> {
        let launch = runRetention(after: seed)
        retentionTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) {
            [weak self] _ in
            Task { @MainActor in self?.runRetention() }
        }
        return launch
    }

    /// Periodic pull (and push of anything pending) for the Mac. CloudKit push
    /// drives sync while awake, but a menu-bar AGENT (`.accessory`, no key
    /// window, resident in the background) is not a reliable push target the way
    /// the foreground iPhone app is — so it also polls on a light cadence to pull
    /// clips copied on other devices and flush its own pending uploads (e.g. an
    /// AI title that landed a beat after the clip). `syncNow()` is a no-op when
    /// sync is off and cheap when the change token is already current, so an idle
    /// tick is just one small round-trip.
    private func scheduleSyncPoll() {
        syncPollTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) {
            [weak self] _ in
            Task { @MainActor in self?.syncController.syncNow() }
        }
    }

    @discardableResult
    private func runRetention(after seed: Task<Void, Never>? = nil) -> Task<Void, Never> {
        Task {
            await seed?.value
            await runRetentionPass(policy: retentionPolicy)
        }
    }

    /// One retention pass through the shared `RetentionPass`, refreshing the recent
    /// list only when the pass actually moved rows — an idle tick every five
    /// minutes has nothing to reload. The tier is read inside the pass, at the
    /// moment its limits are enforced.
    private func runRetentionPass(policy: RetentionPolicy) async {
        guard let grdbForEngines else { return }
        let changed = await RetentionPass(steps: .live(store: grdbForEngines, sync: syncController))
            .run(policy: policy, tier: { self.tier }, now: Date())
        if changed {
            await refreshRecents()
            notifyStoreChanged(for: .clips)
        }
        await pruneExpiredArchivedCopiesIfNeeded()
    }
}
