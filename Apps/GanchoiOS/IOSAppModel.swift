import ClipboardCore
import GanchoAI
import GanchoAppCore
import GanchoDesign
import GanchoKit
import GanchoSync
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WidgetKit

// IOSAppModel mirrors the iOS composition root; split persistence/sync/history
// wiring separately so this SwiftLint adoption stays behavior-preserving.
// swiftlint:disable file_length
// swiftlint:disable type_body_length

@Observable
@MainActor
final class IOSAppModel {
    // swiftlint:enable type_body_length
    /// The search + list state (captures, sections, query, filters, paging,
    /// grouping) lifted into `HistoryListViewModel` so its logic is unit-testable
    /// — the iOS analog of macOS's `PanelSearchModel`. This model owns one and
    /// forwards `captures`/`sections`/`query`/… to it, so the views and their
    /// bindings are unchanged.
    @ObservationIgnored lazy var history: HistoryListViewModel = {
        let history = HistoryListViewModel(source: HistoryStoreSource(store: store, full: full))
        history.meaningSource = self
        return history
    }()
    /// Raw loaded clips — see `HistoryListViewModel.captures`.
    var captures: [ClipItem] {
        get { history.captures }
        set { history.captures = newValue }
    }
    /// Date-grouped sections — see `HistoryListViewModel.sections`.
    var sections: [ClipSectionGroup] {
        get { history.sections }
        set { history.sections = newValue }
    }
    var hints = IntentionalPasteboardSource.ContentHints()
    /// The pasteboard `changeCount` of the last clip captured via the paste
    /// control. When it matches the current `hints.changeCount`, the copy on
    /// the clipboard has already been read — so the status row says "Saved",
    /// not "Sensed, not read". nil until the first capture this session.
    var lastCapturedChangeCount: Int?
    /// Transient feedback on the capture screen, with the kind that decides how
    /// it reads: "Saved" is a success, a Pro upsell is a limit, a load error is
    /// a failure.
    var saveNote: CaptureStatusNote?

    @ObservationIgnored private var saveNoteTask: Task<Void, Never>?
    /// The clip the Paste button just saved, which the card offers to open
    /// for a few seconds.
    var recentPasteSave: RecentPasteSave?
    /// The delete the banner can still undo; nil once it commits or is undone.
    private(set) var undoableDeletion: DeletionTransaction?
    /// Goes up with every list load, which follows every change to the store.
    private(set) var reloadCount = 0
    /// How many clips the active scope holds (All clips or the selected board),
    /// for its chip on the rail. Refreshed with every list load.
    var activeScopeCount: Int?
    @ObservationIgnored private var countedScope: UUID??
    @ObservationIgnored private var scopeCountRequest = 0
    /// Visible clips overall, per board and per kind: the iPad sidebar's
    /// counts. Read only once a sidebar asks for them.
    var scopeCounts: ScopeCountSnapshot?
    @ObservationIgnored var tracksScopeCounts = false
    @ObservationIgnored private var scopeCountsRequest = 0
    @ObservationIgnored private var scopeCountGate = ScopeCountRefreshGate()
    /// This device's name, so rows from another device can say where they came from.
    @ObservationIgnored lazy var currentDeviceName = PlatformDeviceProvenance.currentDeviceName()
    @ObservationIgnored private var recentPasteSaveTask: Task<Void, Never>?
    /// One non-modal curation action produced at the exact third successful use.
    /// Metadata only; exact-threshold dismissal needs no persisted state.
    var reuseSuggestion: ReuseSuggestion?
    /// Search field text — see `HistoryListViewModel.query`.
    var query: String {
        get { history.query }
        set { history.query = newValue }
    }
    /// Active kind filter — see `HistoryListViewModel.kindFilter`.
    var kindFilter: ClipContentKind? {
        get { history.kindFilter }
        set { history.kindFilter = newValue }
    }
    /// The iPad sidebar's type group — see `HistoryListViewModel.kindGroup`.
    var kindGroup: ClipKindFilter {
        get { history.kindGroup }
        set { history.kindGroup = newValue }
    }
    /// nil = "All clips"; otherwise the selected board (a higher axis than the
    /// kind filter). Board identity and membership sync when iCloud is enabled.
    var selectedBoardID: UUID? {
        get { history.selectedBoardID }
        set { history.selectedBoardID = newValue }
    }
    /// nil = all apps; otherwise the source-app filter selected in history.
    var selectedSourceAppBundleID: String? {
        get { history.selectedSourceAppBundleID }
        set { history.selectedSourceAppBundleID = newValue }
    }
    /// Content-free recent app options and aggregate counts.
    var sourceApps: [ClipSourceApp] { history.sourceApps }
    var boards: [Pinboard] = [] {
        didSet { if boards != oldValue { publishBoardSnapshot() } }
    }
    /// A resolved widget/Spotlight deep link; the capture shell consumes it.
    var deepLinkClip: ClipItem?
    /// Row thumbnails, decoded from the store's small cached thumbnail bytes.
    let thumbnails: ClipThumbnailStore
    /// Sharper previews for the clip detail, decoded from the full image.
    let detailImages: ClipThumbnailStore
    @ObservationIgnored private var widgetReloadTask: Task<Void, Never>?
    /// The "last clip ready to paste" Live Activity (Dynamic Island + lock
    /// screen); a no-op when the user hasn't enabled Live Activities.
    let clipActivity = ClipActivityController()
    /// Text read from the open image clip; transient, never stored.
    let manualOCR = ManualOCRSession()

    /// Sync boundary: pull-to-refresh forces a cycle. The controller owns the
    /// engine lifecycle (make/start/stop/reset + the enabled flag); this model
    /// keeps only the status state below and its inline UI mapping. A
    /// `NoopSyncEngine` until the user is Pro on an iCloud-signed-in device and
    /// turned sync on; the adapter swaps in transparently — the pull-to-refresh
    /// contract is identical.
    let syncController: SyncController
    /// This device's answer to "sync with iCloud?"; `setSyncOptIn` changes it.
    var syncOptIn: SyncOptIn
    var isSyncOptInPromptPresented = false
    let backupRestore = BackupRestoreSession()
    private(set) var syncStatus: SyncStatus = .idle
    /// The entitlement tier — readable so the Pro screen can show "free vs Pro"
    /// state, set only here from the purchase handler / debug toggle.
    private(set) var tier: UserTier = .free
    /// Bumped whenever a free-tier limit is hit, so the main screen can surface
    /// the Pro screen instead of letting a transient note dead-end the user.
    var proGateTick = 0
    private let purchases = StoreKitPurchaseHandler()
    @ObservationIgnored private var tierEnforcementTask: Task<Void, Never>?
    private let editingController = ClipEditingController()

    /// Per-device on-device intelligence toggles (the iOS Intelligence screen).
    /// Device-local by design — they gate what runs HERE and never sync; the
    /// enriched results that ride the clip record (title/OCR/sensitive) do.
    /// Stored in the App Group so the keyboard and Save Clipboard read the same.
    var intelligence: IntelligencePreferences {
        didSet {
            intelligence.save(to: SharedCapture.preferences)
            if intelligence.secretDetection != oldValue.secretDetection {
                secretPolicyRevision += 1
            }
        }
    }

    var secretPolicyRevision = 0

    @ObservationIgnored private var secretExceptionKeyLoad: SecretExceptionKeyStore.KeyLoad

    private static func loadSecretExceptionKey() -> SecretExceptionKeyStore.KeyLoad {
        #if DEBUG
            // Simulator UI tests run unsigned on throwaway stores where Keychain
            // access groups return errSecMissingEntitlement.
            if CommandLine.arguments.contains("-use-temp-durable-store") {
                return SecretExceptionKey.random().map { .loaded($0) } ?? .unavailable
            }
        #endif
        return SecretExceptionKeyStore.platformDefault.loadKey()
    }

    /// A Keychain locked before first unlock is asked again; a denied one is not.
    private func retrySecretExceptionKeyIfLocked() {
        guard secretExceptionKeyLoad == .locked else { return }
        secretExceptionKeyLoad = Self.loadSecretExceptionKey()
        if let key = secretExceptionKeyLoad.key { intelligence.secretDetection.exceptionKey = key }
    }

    /// Curated-Library Spotlight donation (snippets + pins only — never raw
    /// history). Turning it off wipes Gancho's Spotlight domain immediately.
    var spotlightIndexing: Bool {
        didSet {
            defaults.set(spotlightIndexing, forKey: "spotlightIndexing")
            refreshSpotlight()
        }
    }
    private let defaults = UserDefaults.standard
    @ObservationIgnored var uiTestPrivateActivityReceiptSeedTask: Task<Void, Never>?
    @ObservationIgnored private let keyboardUpNextWrites = OrderedWrites()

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

    // swiftlint:disable:next function_body_length
    init() {
        let opened = Self.openStore()
        store = opened.durable ?? InMemoryClipboardStore()
        storeDirectory = opened.durable == nil ? nil : opened.directory
        let forceFreeTier = CommandLine.arguments.contains("-force-free-tier")
        SharedCapture.adoptLegacyPreferences(from: defaults)
        LegacyAnalyticsCleanup.run(defaults: defaults)
        var loadedIntelligence = IntelligencePreferences.load(from: SharedCapture.preferences)
        secretExceptionKeyLoad = Self.loadSecretExceptionKey()
        loadedIntelligence.secretDetection.exceptionKey = secretExceptionKeyLoad.key
        intelligence = loadedIntelligence
        spotlightIndexing =
            UserDefaults.standard.object(forKey: "spotlightIndexing") as? Bool ?? true
        #if DEBUG
            // `-share-saves-instantly YES|NO` pins the share sheet's switch,
            // which outlives a run in the App Group.
            if let index = CommandLine.arguments.firstIndex(of: "-share-saves-instantly"),
                CommandLine.arguments.indices.contains(index + 1)
            {
                ShareSheetPreference.setSavesInstantly(CommandLine.arguments[index + 1] == "YES")
            }
        #endif
        // Resolve the capability handles once: feature code holds the facet
        // surface, only engine construction sees the concrete class.
        full = store as? any FullClipStore
        grdbForEngines = store as? GRDBClipboardStore
        thumbnails = ClipThumbnailStore(store: store)
        detailImages = ClipThumbnailStore.detailPreviews(store: store)
        let syncStateURL = SharedStorageLocation.storeDirectory(
            appGroupID: SharedInbox.appGroupID
        ).appendingPathComponent(SyncStateStore.filename)
        syncOptIn = SyncOptIn.load(from: defaults, syncStateURL: syncStateURL)
        syncController = SyncController(
            store: store as? any SyncLocalStore,
            stateStoreURL: syncStateURL,
            hasCloudKitEntitlement: {
                StoreBootstrap.request().allowsCloudSync
                    && CloudKitEntitlements.currentTaskAllowsSync()
            },
            makeEngine: Self.syncEngineFactory)
        // Sync status/idle mapping stays here (the views observe `syncStatus`);
        // the controller only drives the engine lifecycle and calls back.
        syncController.onStatus = { [weak self] status in
            guard let self else { return }
            let wasSyncing = self.syncStatus == .syncing
            self.syncStatus = status
            if case .upToDate(let at) = status { WidgetState.syncedAt = at ?? .now }
            // A finished cycle may have pulled new boards/clips from iCloud.
            // Refresh the lists so they appear without having to background and
            // reopen the app.
            if wasSyncing, status != .syncing {
                await self.refreshBoards()
                await self.search()
                self.reloadWidgets()
                // Another device may have deleted a snippet or a pin.
                self.refreshSpotlight()
            }
        }
        syncController.onIdle = { [weak self] in
            self?.syncStatus = .idle
            WidgetState.syncedAt = nil
        }
        // Content-free sync-trouble trail → the Privacy Center's "Recent issues"
        // (fetched records that fail to decode/apply, non-transient save errors).
        syncController.diagnostics = diagnostics
        purchases.onTierChange = { [weak self] tier in
            guard !forceFreeTier, let self else { return }
            Task { await self.applyTier(tier) }
        }
        Task {
            await finishInterruptedDeletions()
            let resolved: UserTier
            if forceFreeTier {
                resolved = .free
            } else {
                var current = await purchases.currentTier()
                #if DEBUG
                    if DebugFlags.forcePro { current = .pro }
                #endif
                resolved = current
            }
            await applyTier(resolved)
            offerSyncIfNeeded()
        }
        // Log a data-loss-level storage failure eagerly (before any view reads
        // the diagnostics log), so the Privacy Center shows it the moment it
        // opens. The log isn't @Observable-tracked, so a later record wouldn't
        // refresh an open screen.
        recordStorageHealthIfNeeded()
        seedSampleClipsIfRequested()
        #if DEBUG
            pinLongSaveNoteIfRequested()
        #endif
        uiTestPrivateActivityReceiptSeedTask = seedDurableUITestFixturesIfRequested()
    }

    /// UI-test hook: seed a few KNOWN synthetic clips through the normal capture
    /// pipeline so the history list is deterministic for the automated flows.
    /// Strictly gated on BOTH the launch arg and the ephemeral store, so a real
    /// user's durable history is never touched and a normal launch (no arg) is a
    /// byte-for-byte no-op. The seed content is synthetic and non-secret.
    private func seedSampleClipsIfRequested() {
        guard ProcessInfo.processInfo.arguments.contains("-seed-sample-clips"),
            storageIsEphemeral
        else { return }
        Task {
            for capture in [
                PasteboardCapture(text: "seed alpha"),
                PasteboardCapture(text: "https://seed.example/one"),
                PasteboardCapture(text: "seed beta")
            ] {
                await ingest(capture)
            }
        }
    }

    /// Applies a tier change and enforces free/Pro archiving rules so upgrading
    /// to Pro immediately releases archived clips.
    private func applyTier(_ newTier: UserTier) async {
        tier = newTier
        syncController.configure(tier: tier, optIn: syncOptIn)
        guard let grdb = grdbForEngines else { return }
        let previous = tierEnforcementTask
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, self.tier == newTier else { return }
            _ = try? await TierEnforcement(store: grdb)
                .enforce(tier: newTier, confirmedTier: Self.confirmedTier)
            guard self.tier == newTier else { return }
            await self.search()
            WidgetCenter.shared.reloadAllTimelines()
        }
        tierEnforcementTask = task
        await task.value
    }

    /// UI tests force a free tier that StoreKit can't confirm.
    private static func confirmedTier() async -> UserTier? {
        if CommandLine.arguments.contains("-force-free-tier") { return .free }
        return await StoreKitEntitlement.confirmedTier()
    }

    /// Whether this device can make App Store payments (parental controls, MDM).
    var isPurchaseAvailable: Bool {
        purchases.isPurchaseAvailable
    }

    /// Starts a StoreKit 2 purchase and updates the tier on verified success.
    /// `-force-free-tier` keeps UI checks free even with a local StoreKit file.
    func buyPlan(_ plan: ProProduct.Plan) async -> PurchaseOutcome {
        guard !CommandLine.arguments.contains("-force-free-tier") else { return .failed }
        do {
            let outcome = try await purchases.purchase(plan)
            if outcome == .entitled {
                await applyTier(.pro)
            }
            return outcome
        } catch {
            return .failed
        }
    }

    /// Restores a prior Pro purchase (Universal Purchase on this Apple ID) and
    /// reconciles the tier + sync, distinguishing nothing-to-restore from an
    /// error so the Pro screen reports the honest answer.
    func restoreProResult() async -> RestoreOutcome {
        let forceFreeTier = CommandLine.arguments.contains("-force-free-tier")
        do {
            let restored = try await purchases.restorePurchases()
            if !forceFreeTier {
                await applyTier(await purchases.currentTier())
            }
            return (restored && !forceFreeTier) ? .restored : .nothingToRestore
        } catch {
            return RestoreOutcome(restoreError: error)
        }
    }

    /// Convenience wrapper preserved for callers that only need a boolean.
    @discardableResult
    func restorePro() async -> Bool {
        await restoreProResult() == .restored
    }

    #if DEBUG
        /// QA-only: flip Pro on/off without a purchase (iOS has no purchase UI
        /// and StoreKit testing doesn't span devices). Persists the flag and
        /// re-arms sync immediately. Compiled out of release builds.
        func setDebugForcePro(_ on: Bool) {
            UserDefaults.standard.set(on, forKey: "gancho-force-pro")
            Task {
                await applyTier(on ? .pro : await purchases.currentTier())
            }
        }

        /// QA-only: drop the saved CKSyncEngine state so the next cycle re-fetches
        /// every zone from scratch. Fixes a device whose token drifted ahead of
        /// what it actually stored (older records never re-arrive on an
        /// incremental fetch). Local rows are kept; remote records re-upsert.
        func resetSyncAndRepull() {
            syncController.reset(tier: tier, optIn: syncOptIn)
        }
    #endif

    /// Foreground maintenance: purge expired history (the "auto-expires after
    /// 10 minutes" promise for secrets) and apply free-tier ceilings, then
    /// refresh the visible list. Mirrors the Mac's timer-driven pass — iOS has
    /// no retention-policy UI yet, so the policy loads its defaults until a
    /// settings surface exists.
    ///
    /// Throttled: foregrounding is frequent but the purge + tier pass (with
    /// its orphan-blob directory sweep) is not launch-critical, so it runs at
    /// most once per interval. The timestamp persists in UserDefaults so a
    /// relaunch doesn't reset the clock.
    private static let maintenanceInterval: TimeInterval = 10 * 60
    private static let lastMaintenanceKey = "ios-last-maintenance-at"

    /// - Parameters:
    ///   - refreshingList: false for a run with no one watching (backgrounding,
    ///     BGAppRefresh), which skips the list reload.
    ///   - ignoringThrottle: true when the caller is a rare, explicitly
    ///     scheduled run that must not be skipped just because the app happened
    ///     to be open minutes ago.
    @discardableResult
    func runMaintenance(
        refreshingList: Bool = true, ignoringThrottle: Bool = false
    ) async -> Bool {
        guard let grdb = grdbForEngines else { return false }
        if !ignoringThrottle,
            let last = defaults.object(forKey: Self.lastMaintenanceKey) as? Date,
            Date().timeIntervalSince(last) < Self.maintenanceInterval
        {
            return false
        }
        let policy = RetentionPolicy.load(from: SharedCapture.preferences)
        var steps = RetentionPass.Steps.live(store: grdb, sync: syncController)
        steps.enforceTier = { tier in
            try await TierEnforcement(store: grdb)
                .enforce(tier: tier, confirmedTier: Self.confirmedTier)
        }
        await RetentionPass(steps: steps).run(policy: policy, tier: { self.tier }, now: Date())
        defaults.set(Date(), forKey: Self.lastMaintenanceKey)
        // Also catches an insert the keyboard logged just as the switch went off.
        if !KeyboardUpNextPreference.isEnabled() { try? await grdb.clearPasteEvents() }
        // Immediate: a background run may be suspended before a debounce fires.
        WidgetCenter.shared.reloadAllTimelines()
        if refreshingList { await search() }
        return true
    }

    /// Both ways leave an empty log: off stops the keyboard before the erase, and
    /// on starts it after one, dropping a row that slipped past the last erase.
    func setKeyboardUpNext(_ on: Bool) {
        let grdb = grdbForEngines
        keyboardUpNextWrites.enqueue {
            if !on { KeyboardUpNextPreference.setEnabled(false) }
            try? await grdb?.clearPasteEvents()
            if on { KeyboardUpNextPreference.setEnabled(true) }
        }
    }

    /// Resolves a `gancho://clip/<id>` link and hands the clip to the shell.
    /// A clip deleted since the widget rendered gets a note, not a blank page;
    /// a foreign link is ignored.
    func handleDeepLink(_ url: URL) {
        guard let id = WidgetClips.clipID(fromDeepLink: url) else { return }
        Task {
            let resolved: ClipItem?
            if let listed = captures.first(where: { $0.id == id }) {
                resolved = listed
            } else {
                resolved = try? await full?.item(id: id)
            }
            guard let resolved else {
                flashNote(String(localized: "This clip is no longer available"), kind: .failure)
                return
            }
            deepLinkClip = resolved
        }
    }

    /// The freshest copy of a clip a sheet captured earlier, so its pin and
    /// title follow edits made while it is open.
    func liveClip(_ clip: ClipItem) -> ClipItem {
        captures.first { $0.id == clip.id } ?? clip
    }

    /// Refreshes home/lock-screen widgets after the recent list changes,
    /// coalescing bursts such as an inbox drain into one reload.
    func reloadWidgets() {
        widgetReloadTask?.cancel()
        widgetReloadTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    func refreshBoards() async {
        guard let full else { return }
        boards = (try? await full.pinboards()) ?? []
    }

    /// The boards the share sheet offers, sealed in the App Group: the
    /// extension never opens the store.
    private func publishBoardSnapshot() {
        guard store.isDurable,
            let key = try? StoreContentKey.load(
                keychainAccessGroup: KeychainPassphraseStore.iosSharedAccessGroup)
        else { return }
        try? SharedBoardSnapshot.inAppGroup(key: key)?.write(boards)
    }

    private func recordBoardFailure(_ message: String.LocalizationValue) {
        diagnostics.record(String(localized: "Boards"), String(localized: message))
    }

    /// Scope the history list to a board (or back to All clips) and refresh —
    /// the one path both the rail and the boards home go through.
    func selectBoard(_ id: UUID?) {
        selectedBoardID = id
        Task { await search() }
    }

    /// How many of the Free boards are in use; nil on Pro, which has no limit.
    var freeBoardUsage: LibraryProMeter.Ceiling? {
        guard tier != .pro else { return nil }
        let userBoards = boards.filter { !$0.isSystem }.count
        return LibraryProMeter(boards: userBoards, pins: 0, snippets: 0)
            .ceilings.first { $0.kind == .boards }
    }

    /// Total non-archived clips — the "All clips" count on the boards home.
    func clipCount() async -> Int {
        guard let full else { return 0 }
        return (try? await full.count()) ?? 0
    }

    /// How many clips a board holds — its count on the boards home.
    func clipCount(in board: Pinboard) async -> Int {
        guard let full else { return 0 }
        return (try? await full.count(inBoard: board.id)) ?? 0
    }

    /// Every scope's count for the boards home, without the clips being deleted.
    func visibleScopeCounts() async -> ScopeCountSnapshot? {
        try? await full?.scopeCounts(excluding: deletions.pendingIDs)
    }

    /// Promote a clip to a reusable snippet — the peek's "Save as snippet".
    /// Honors the shared free-tier gate and only confirms a durable write.
    @discardableResult
    func saveAsSnippet(_ item: ClipItem) async -> Bool {
        guard let full else { return false }
        switch await curationController.promoteToSnippet(
            item, tier: tier, store: full, deletions: deletions)
        {
        case .promoted:
            await search()
            refreshSpotlight()
            // Refresh first so the two-second confirmation remains visible
            // after the durable mutation has settled and the UI is idle.
            flashNote(String(localized: "Saved as snippet"), kind: .success)
            return true
        case .freeLimitReached:
            proGateTick += 1
        case .clipUnavailable:
            await search()
        case .failed:
            diagnostics.record(
                String(localized: "Snippets"), String(localized: "Couldn’t save the snippet."))
        }
        return false
    }

    /// The snippets, newest first, for the boards home.
    func snippetList() async -> [ClipItem] {
        guard let full else { return [] }
        let snippets = (try? await full.snippets()) ?? []
        return snippets.filter { !deletions.isPending($0.id) }
    }

    /// The Privacy Center's Verify: re-reads the store on this iPhone, no network.
    func verifyEncryption() async -> StoreEncryptionReport? {
        await grdbForEngines?.encryptionReport()
    }

    /// Clips masked as secrets right now, for Settings' Privacy subtitle.
    func maskedCount() async -> Int {
        guard let full else { return 0 }
        return (try? await full.sensitiveCount()) ?? 0
    }

    /// Boards whose last change hasn't reached iCloud yet.
    func boardsAwaitingSync() async -> Set<UUID> {
        guard let grdbForEngines else { return [] }
        return Set(((try? await grdbForEngines.pendingBoardUploads()) ?? []).map(\.id))
    }

    /// Whether a clip is already a snippet, for the detail's Snippet button.
    func isSnippet(_ item: ClipItem) async -> Bool {
        guard let full, let snippets = try? await full.snippets() else { return false }
        return snippets.contains { $0.id == item.id }
    }

    /// Persists a user-authored title and schedules sync only after the durable
    /// write succeeds. The detail view retains its local draft on failure.
    func updateClipTitle(_ item: ClipItem, title: String) async -> Bool {
        guard let full else { return false }
        switch await editingController.updateTitle(
            item, title: title, store: full, engine: syncController.engine)
        {
        case .saved:
            await search()
            // The donated title/preview may have just changed.
            refreshSpotlight()
            reloadWidgets()
            return true
        case .unchanged:
            return true
        case .emptyContent, .notEditable:
            return false
        case .clipUnavailable:
            await search()
            return false
        case .failed:
            diagnostics.record(
                String(localized: "Editing"), String(localized: "Couldn’t save the title."))
            return false
        }
    }

    /// Persists an explicit text-body edit and refreshes list metadata without
    /// ever copying the user-authored body into diagnostics.
    func updateClipText(_ item: ClipItem, text: String) async -> Bool {
        guard let full else { return false }
        switch await editingController.updateText(
            item, text: text, store: full, engine: syncController.engine)
        {
        case .saved:
            await search()
            // The donated title/preview may have just changed.
            refreshSpotlight()
            reloadWidgets()
            return true
        case .unchanged:
            return true
        case .emptyContent, .notEditable:
            return false
        case .clipUnavailable:
            await search()
            return false
        case .failed:
            diagnostics.record(
                String(localized: "Editing"), String(localized: "Couldn’t save the content."))
            return false
        }
    }

    enum NotSecretResult: Sendable, Equatable {
        case demoted(ClipItem)
        case partiallyAllowed(remainingCount: Int)
        case requiresFullClipSelection
        case keyUnavailableForPartialAllow
        case findingsChanged
        case noSelection
        case unavailable
        case failed
    }

    struct PendingNotSecret: Identifiable, Equatable {
        let id = UUID()
        let item: ClipItem
        let summaries: [ClipSecretDemotionController.FindingSummary]
        let contentHash: String
    }

    /// Identifies the first matched category and remaining count (content-free).
    func detectedSecretSummary(
        for item: ClipItem
    ) async -> ClipSecretDemotionController.DetectedSummary? {
        guard let full else { return nil }
        return await secretDemotionController.detectedSummary(
            for: item, policy: intelligence.secretDetection, store: full)
    }

    /// Loads content-free finding groups after retrying a locked Keychain key.
    func loadNotSecretFindings(
        for item: ClipItem
    ) async
        -> ClipSecretDemotionController
        .FindingsLoadResult
    {
        guard let full else { return .unavailable }
        retrySecretExceptionKeyIfLocked()
        return await secretDemotionController.findingSummaries(
            for: item, policy: intelligence.secretDetection, store: full)
    }

    /// Applies a scoped "Not a secret" selection and returns a typed result so
    /// the detail screen can show inline guidance or refresh remaining findings.
    func markNotSecret(
        _ item: ClipItem,
        selectedGroupIDs: Set<String>,
        expectedContentHash: String
    ) async -> NotSecretResult {
        guard let full else { return .unavailable }
        retrySecretExceptionKeyIfLocked()
        switch await secretDemotionController.markNotSecret(
            item,
            selectedGroupIDs: selectedGroupIDs,
            expectedContentHash: expectedContentHash,
            policy: intelligence.secretDetection,
            store: full,
            syncEngine: syncController.engine)
        {
        case .demoted(let updated, let content, let exception):
            if let exception { intelligence.secretDetection.allow(exception) }
            await search()
            refreshSpotlight()
            reloadWidgets()
            let outcome = ingestionCoordinator.enrichmentOutcome(
                for: updated, content: content,
                configuration: ingestionConfiguration(precomputedKind: nil))
            enrich(outcome)
            return .demoted(updated)
        case .partiallyAllowed(let exception, let remainingCount):
            intelligence.secretDetection.allow(exception)
            return .partiallyAllowed(remainingCount: remainingCount)
        case .requiresFullClipSelection:
            return .requiresFullClipSelection
        case .keyUnavailableForPartialAllow:
            return .keyUnavailableForPartialAllow
        case .findingsChanged:
            return .findingsChanged
        case .noSelection:
            return .noSelection
        case .alreadyNotSensitive, .clipUnavailable:
            await search()
            return .unavailable
        case .failed:
            diagnostics.record(
                String(localized: "Secrets"),
                String(localized: "Couldn’t update this clip."))
            return .failed
        }
    }

    /// "Mark as secret": masks the clip again, retracts it from iCloud, and
    /// forgets the exception it created.
    func markSecret(_ item: ClipItem) async -> ClipItem? {
        guard let full else { return nil }
        switch await secretDemotionController.markSecret(
            item,
            policy: intelligence.secretDetection,
            store: full,
            syncEngine: syncController.engine,
            sensitiveLifetime: RetentionPolicy.load(from: SharedCapture.preferences)
                .sensitiveLifetime)
        {
        case .marked(let updated, let text):
            intelligence.secretDetection.revoke(clipID: updated.id, fullText: text)
            await search()
            refreshSpotlight()
            reloadWidgets()
            return updated
        case .alreadySensitive:
            intelligence.secretDetection.revoke(clipID: item.id, fullText: nil)
            await search()
            return nil
        case .clipUnavailable:
            await search()
            return nil
        case .failed:
            diagnostics.record(
                String(localized: "Secrets"),
                String(localized: "Couldn’t update this clip."))
            return nil
        }
    }

    /// Whether "Mark as secret" applies: a clip demoted on this device.
    func canMarkSecret(_ item: ClipItem) -> Bool {
        !item.isSensitive && item.kind != .image
            && intelligence.secretDetection.wasDemoted(clipID: item.id)
    }

    func clearSecretExceptions() {
        intelligence.secretDetection.clearExceptions()
    }

    /// Creates a board and queues its metadata for sync, so it shows up on the
    /// user's other devices. The built-in Favorites board never counts against
    /// the free limit.
    func createBoard(named name: String) {
        guard let full else { return }
        Task {
            // No trim here any more: `BoardsController` owns that rule now, so
            // macOS cannot keep creating blank-named boards this shell refused.
            let outcome = await BoardsController().createBoard(
                name: name, filing: nil, store: full, engine: syncController.engine,
                isPro: tier == .pro,
                // Don't dead-end on a vanishing note: surface the Pro screen.
                onFreeLimit: { self.proGateTick += 1 },
                onAssigned: {})
            if outcome == .failed {
                recordBoardFailure("Couldn’t create the board.")
            }
            guard outcome != .blocked else { return }
            await refreshBoards()
        }
    }

    /// Create a board and file `item` into it in one step — the inline "+New
    /// board" path of the move-to-board sheet, where a clip is the reason the
    /// board is being made. Returns the new board's id so the sheet can refresh
    /// its checkmarks; nil if the name is blank once trimmed, the board limit is
    /// hit, or the create fails.
    @discardableResult
    func createBoard(named name: String, filing item: ClipItem) async -> UUID? {
        guard let full else { return nil }
        let outcome = await BoardsController().createBoard(
            name: name, filing: item, store: full, engine: syncController.engine,
            isPro: tier == .pro,
            onFreeLimit: {
                self.flashNote(String(localized: "Upgrade to Pro for more boards"), kind: .limit)
            },
            onAssigned: {})
        if outcome == .failed {
            recordBoardFailure("Couldn’t create the board.")
        } else if case .created(_, filedClip: false) = outcome {
            recordBoardFailure("The board was created, but the clip couldn’t be added.")
        }
        await refreshBoards()
        await search()
        guard case .created(let boardID, filedClip: true) = outcome else { return nil }
        return boardID
    }

    /// The boards a clip belongs to — drives the detail screen's checkmarks.
    func boardMembership(for item: ClipItem) async -> Set<UUID> {
        guard let full else { return [] }
        return (try? await full.boardIDs(forClip: item.id)) ?? []
    }

    /// Suggest the board this clip probably belongs to. The toggle, the
    /// sensitive-clip rule and the vote all live in the facade so macOS cannot
    /// answer this differently.
    func suggestedBoard(for item: ClipItem) async -> Pinboard? {
        await intelligenceFacade.suggestedBoard(
            for: item, store: full, autoBoardEnabled: intelligence.autoBoard)
    }

    /// Add or remove a clip from one board. Membership rides the clip's sync
    /// record, so enqueue the changed clip immediately after the local write.
    @discardableResult
    func setBoardMembership(_ item: ClipItem, board: Pinboard, member: Bool) async -> Bool {
        guard let full else { return false }
        let succeeded = await BoardsController().setBoardMembership(
            item, board: board, member: member, store: full, engine: syncController.engine)
        guard succeeded else {
            recordBoardFailure(
                member
                    ? "Couldn’t add the clip to the board."
                    : "Couldn’t remove the clip from the board.")
            return false
        }
        await search()
        return true
    }

    /// Rename a user board and propagate the new name (no-op on Favorites — the
    /// shared controller guards `isSystem`).
    func renameBoard(_ board: Pinboard, name: String) {
        guard let full else { return }
        Task {
            let outcome = await BoardsController().renameBoard(
                board, name: name, store: full, engine: syncController.engine)
            if outcome == .failed {
                recordBoardFailure("Couldn’t rename the board.")
            }
            await refreshBoards()
        }
    }

    @discardableResult
    func updateBoardIdentity(_ board: Pinboard, colorHex: String?, emoji: String?) async -> Bool {
        guard let full else { return false }
        let outcome = await BoardsController().updateBoardIdentity(
            board, colorHex: colorHex, emoji: emoji, store: full,
            engine: syncController.engine)
        if outcome == .failed {
            recordBoardFailure("Couldn’t update the board appearance.")
        }
        await refreshBoards()
        return outcome != .failed
    }

    /// Delete a user board. When sync is on, tombstone it so the removal reaches
    /// the other devices; otherwise a plain local delete. Favorites is protected.
    func deleteBoard(_ board: Pinboard) {
        guard !board.isSystem, let full else { return }
        Task {
            let outcome = await BoardsController().deleteBoard(
                board, store: full, engine: syncController.engine,
                syncEnabled: syncController.isEnabled)
            if outcome == .failed {
                recordBoardFailure("Couldn’t delete the board.")
            }
            if outcome == .changed, selectedBoardID == board.id { selectedBoardID = nil }
            await refreshBoards()
            await search()
        }
    }

    /// The recent list (no query, no board) is the only date-grouped, paginated
    /// view — see `HistoryListViewModel.isGroupedView`.
    var isGroupedView: Bool { history.isGroupedView }

    /// `captures` narrowed by the kind filter — see `HistoryListViewModel`.
    var visibleClips: [ClipItem] { history.visibleClips }
    var searchFailure: ClipSearchError? { history.searchFailure }
    var isSearching: Bool { history.isSearching }

    func search() async {
        let interval = Signpost.queryToResults.begin()
        await history.search()
        reloadCount += 1
        Signpost.queryToResults.end(interval)
        await refreshActiveScopeCount()
        let recount = scopeCountGate.shouldRecount(query: query)
        if tracksScopeCounts, recount { await refreshScopeCounts() }
    }

    func refreshScopeCounts() async {
        guard let full else { return }
        scopeCountsRequest += 1
        let request = scopeCountsRequest
        guard let counts = try? await full.scopeCounts(excluding: deletions.pendingIDs),
            request == scopeCountsRequest
        else { return }
        scopeCounts = counts
    }

    private func refreshActiveScopeCount(force: Bool = false) async {
        // Typing doesn't change a scope's total: count when the scope changes,
        // or on a load with no query (which every store change triggers).
        guard force || query.isEmpty || countedScope != .some(selectedBoardID) else { return }
        scopeCountRequest += 1
        let request = scopeCountRequest
        let board = selectedBoardID.flatMap { id in boards.first { $0.id == id } }
        let count: Int
        if let board { count = await clipCount(in: board) } else { count = await clipCount() }
        // Only the newest count lands, and only for the scope still shown.
        guard request == scopeCountRequest, board?.id == selectedBoardID else { return }
        // A delete awaiting Undo is still stored, and already off the list.
        let held = deletions.pendingIDs
        let hidden = board == nil ? held.count : captures.count { held.contains($0.id) }
        activeScopeCount = max(0, count - hidden)
        countedScope = .some(selectedBoardID)
    }

    func headerCount(for group: ClipSectionGroup) -> HeaderCount? {
        history.headerCount(for: group)
    }
    var listCount: HeaderCount? { history.listCount }
    /// Clips related by meaning to the typed query — see `HistoryListViewModel.related`.
    var relatedClips: [ClipItem] { history.related }

    func refreshSourceApps() async { await history.refreshSourceApps() }

    /// Append the next page as the list nears its end (infinite scroll).
    func loadMoreIfNeeded(_ item: ClipItem) async { await history.loadMoreIfNeeded(item) }

    /// Lazy share payload; rich text is re-classified with the capture rules.
    func shareItem(for item: ClipItem) -> ClipShareItem {
        let policy = intelligence.secretDetection
        return ClipShareItem(id: item.id, kind: item.kind, store: store) { text in
            SensitiveDataDetector().shouldConceal(text, policy: policy)
        }
    }

    /// 1-tap copy with haptic confirmation.
    func copyToPasteboard(_ item: ClipItem) async {
        guard let content = try? await store.content(for: item.id) else {
            // Silent before: the user tapped Copy, felt the (missing) result, and
            // pasted stale content. Say the load failed instead.
            flashNote(String(localized: "Couldn’t load this clip — try again."), kind: .failure)
            diagnostics.record(
                String(localized: "Copy"),
                String(localized: "A clip’s content couldn’t be loaded."))
            return
        }
        UIPasteboard.general.setClip(content)
        Haptic.success.play()
        // Frecency signal: iOS's "use" is the Copy tap (there's no paste-back).
        // The atomic return contains metadata only and never flags a re-upload.
        let suggestion = try? await full?.recordUseAndSnippetSuggestion(
            id: item.id, now: .now,
            requiredUses: SnippetLimits.promotionSuggestionUseThreshold, isPaste: false)
        // Copying a clip is the truest "ready to paste" moment — it's on the
        // pasteboard now — so surface it on the Live Activity too.
        clipActivity.show(item, sync: ClipSyncBadge(syncStatus, for: item))
        try? await full?.recordPrivateReuse(targetAppBundleID: nil, itemCount: 1, at: .now)
        if let suggestion { await presentReuseSuggestion(suggestion) }
    }

    /// Resolves the one curation prompt for this use. Auto-board keeps priority
    /// so the copy moment never stacks a board prompt and a snippet prompt.
    private func presentReuseSuggestion(_ item: ClipItem) async {
        let destination: ReuseSuggestion.Destination
        if let board = await suggestedBoard(for: item) {
            destination = .board(board)
        } else {
            destination = .snippet
        }
        reuseSuggestion = ReuseSuggestion(item: item, destination: destination)
    }

    func dismissReuseSuggestion() {
        reuseSuggestion = nil
    }

    func acceptReuseSuggestion() async {
        guard let suggestion = reuseSuggestion else { return }
        reuseSuggestion = nil
        switch suggestion.destination {
        case .board(let board):
            _ = await setBoardMembership(suggestion.item, board: board, member: true)
        case .snippet:
            await saveAsSnippet(suggestion.item)
        }
    }

    // MARK: - Smart paste (deterministic + on-device Apple Intelligence)

    private let intelligenceFacade = ClipIntelligenceFacade()

    /// Available when the Smart Paste toggle is on. Deterministic actions such
    /// as PII redaction do not need Apple Intelligence, so model availability
    /// gates only model-backed rewrites and translations.
    var smartPasteAvailable: Bool { intelligence.smartPaste }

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
                return TranslationUITestFixture.engines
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

    /// A grounded answer plus the clips it was drawn from (for citing/copying).
    struct ClipboardAnswer: Identifiable, Sendable {
        let id = UUID()
        let answer: String
        let sources: [ClipItem]
    }

    var askAvailable: Bool { ClipIntelligenceFacade.askAvailable }

    /// Maps the shared ask-your-clipboard outcome onto this app's localized
    /// answer copy. Retrieval, the sensitive-clip filter and availability all
    /// live in the facade; only these strings are iOS's own.
    func askClipboard(_ question: String) async -> ClipboardAnswer? {
        switch await intelligenceFacade.ask(
            question, store: full, useSemantic: intelligence.semanticSearch,
            excluding: deletions.pendingIDs)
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

    func togglePin(_ item: ClipItem) async {
        guard let full else { return }
        switch await curationController.togglePin(
            item, tier: tier, store: full, engine: syncController.engine, deletions: deletions)
        {
        case .pinned, .unpinned:
            Haptic.toggle.play()
            await reloadAfterPinChange()
        case .alreadyPinned, .alreadyUnpinned, .clipUnavailable:
            await reloadAfterPinChange()
        case .freeLimitReached:
            Haptic.limit.play()
            proGateTick += 1
        case .failed:
            Haptic.failure.play()
            diagnostics.record(
                String(localized: "Pins"), String(localized: "Couldn’t update the pin."))
        }
    }

    private func reloadAfterPinChange() async {
        await search()
        refreshSpotlight()
        reloadWidgets()
    }

    /// Hides the clip at once and deletes it, here and on every synced device,
    /// when the undo window closes. Deletes still inside their window fold
    /// into one, so a single Undo restores them all.
    func delete(_ item: ClipItem) {
        let transaction = deletions.beginDeletion(
            (undoableDeletion?.clipIDs ?? []) + [item.id],
            savedAt: [item.id: item.createdAt],
            performDelete: { [weak self] ids in await self?.commitDeletion(ids) },
            didFinish: { [weak self] ids in await self?.reconcileAfterDeletion(ids) })
        // Empty when the clip is already being deleted for good.
        guard !transaction.clipIDs.isEmpty else { return }
        undoableDeletion = transaction
        history.hiddenIDs = deletions.pendingIDs
        if reuseSuggestion?.item.id == item.id { reuseSuggestion = nil }
        if recentPasteSave?.clipID == item.id { recentPasteSave = nil }
        Haptic.removal.play()
        UIAccessibility.post(
            notification: .announcement, argument: String(localized: "Clip deleted"))
        Task { await refreshCountsAroundDeletion() }
    }

    func undoDeletion() {
        guard let transaction = undoableDeletion else { return }
        undoableDeletion = nil
        let wasOpen = transaction.clipIDs.contains(where: deletions.isPending)
        deletions.undo(transaction) { [weak self] _ in await self?.refreshCountsAroundDeletion() }
        history.hiddenIDs = deletions.pendingIDs
        guard wasOpen else { return }
        Haptic.restore.play()
        UIAccessibility.post(
            notification: .announcement, argument: String(localized: "Delete undone"))
    }

    /// Closes every undo window now. iOS suspends a backgrounded app, and a
    /// deleted clip must not survive because its timer never ran. A save calls it
    /// too: the same content would land on the hidden row and be deleted with it.
    func commitPendingDeletions() async {
        await deletions.commitPending()
    }

    /// Deletes what an earlier launch hid but did not live to delete. Runs before
    /// sync starts, which then sends the tombstones it finds.
    private func finishInterruptedDeletions() async {
        guard store.isDurable else { return }
        history.hiddenIDs = deletions.pendingIDs
        await deletions.commitInterrupted(
            performDelete: { [weak self] ids in await self?.commitDeletion(ids) },
            didFinish: { [weak self] ids in await self?.reconcileAfterDeletion(ids) })
    }

    private func commitDeletion(_ ids: [UUID]) async {
        // The window is closed: the banner can't offer an Undo any more.
        if undoableDeletion?.clipIDs == ids { undoableDeletion = nil }
        let outcome = await deletionWorkflow.delete(
            ids: ids,
            store: store,
            syncStore: full,
            engine: syncController.engine,
            // Not `isEnabled`: at launch the sync engine is not configured yet, and
            // a row whose upload was never confirmed would leave no tombstone.
            syncEnabled: syncOptIn.allowsSync,
            cutoffs: deletions.cutoffs)
        // Match on the case, not on `propagated`: with sync on but no durable
        // facet the workflow deletes locally and reports `propagated: false`,
        // which is a success. Anything else means a row survived locally, and
        // the list refresh after the commit puts it back on screen.
        if outcome.failedIDs(of: ids).isEmpty { return }
        diagnostics.record(
            String(localized: "History"),
            String(localized: "Couldn’t delete this clip."))
    }

    private func reconcileAfterDeletion(_ ids: [UUID]) async {
        var removed = Set<UUID>()
        for id in ids {
            do {
                if try await store.item(id: id) == nil { removed.insert(id) }
            } catch {
                // A failed read proves nothing: the reload below settles it.
            }
        }
        history.remove(removed)
        // The delete failed, or the same content was saved again meanwhile.
        if removed.count < ids.count { await search() }
        history.hiddenIDs = deletions.pendingIDs
        await refreshCountsAroundDeletion()
        reloadWidgets()
        refreshSpotlight()
    }

    private func refreshCountsAroundDeletion() async {
        await refreshActiveScopeCount(force: true)
        if tracksScopeCounts { await refreshScopeCounts() }
    }

    /// How many clips without a sync record this iPhone's key can't open. A
    /// failed scan reads as zero and is recorded in Recent issues.
    func unrecoverableClipCount() async -> Int {
        guard let full else { return 0 }
        do {
            return try await full.unrecoverableLocalClipIDs().count
        } catch is CancellationError {
            return 0
        } catch {
            diagnostics.record(
                String(localized: "History"),
                String(localized: "Couldn’t check for unreadable clips."))
            return 0
        }
    }

    /// Synced clips this iPhone's key can't open that iCloud couldn't restore. A
    /// failed scan reads as zero and is recorded in Recent issues.
    func unrecoverableSyncedClipCount() async -> Int {
        guard let full else { return 0 }
        do {
            return try await full.unrecoverableSyncedClipIDs().count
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
        guard let full,
            let outcome = await UnrecoverableClipRemoval().remove(scanner: full)
        else { return }
        switch outcome {
        case .deleted:
            break
        case .partial, .failed:
            diagnostics.record(
                String(localized: "History"),
                String(localized: "Couldn’t delete every clip — the ones that remain were kept."))
        }
        await search()
        reloadWidgets()
        refreshSpotlight()
    }

    /// Re-donates the curated Library to Spotlight (or wipes the domain when
    /// the toggle is off). Fire-and-forget at utility priority — a reconcile
    /// recomputes the whole small curated set, so it never needs to know WHAT
    /// changed and never rides a user interaction's critical path.
    func refreshSpotlight() { spotlightCoordinator.requestReconcile() }

    /// Reads the store and the toggle when a pass runs, not when it was asked for.
    private func makeSpotlightCoordinator() -> SpotlightCoordinator {
        let spotlight = LibrarySpotlightService(index: CoreSpotlightIndexer())
        return SpotlightCoordinator(
            coalescer: SpotlightCoordinator.defaultCoalescer,
            reconcile: { [weak self] in
                guard let self, let full else { return nil }
                return await spotlight.reconcile(store: full, enabled: spotlightIndexing)
            },
            onFailure: { [weak self] in
                self?.diagnostics.record(
                    String(localized: "Spotlight"),
                    String(localized: "Couldn’t update the Spotlight index."))
            })
    }

    /// The background path waits for the newest update before the store suspends.
    func waitForSpotlight() async { await spotlightCoordinator.waitUnlessCancelled() }

    private let source = IntentionalPasteboardSource()
    private let inboxDrainer = SharedInboxDrainer()
    private let curationController = ClipCurationController()
    private let deletionWorkflow = ClipDeletionWorkflow()
    /// Deletes inside their undo window: still stored, held out of the lists.
    private let deletions = DeletionCoordinator(
        grace: IOSAppModel.undoWindow(), journal: PendingDeletionJournal(defaults: .standard))
    @ObservationIgnored private lazy var spotlightCoordinator = makeSpotlightCoordinator()
    private let secretDemotionController = ClipSecretDemotionController()
    private let ingestionCoordinator = ClipIngestionCoordinator()
    private let enrichmentScheduler = EnrichmentScheduler()
    /// Durable store in the App Group container (shared family location);
    /// in-memory fallback keeps the app usable if the container is missing.
    let store: any ClipboardStore
    /// Where the durable store lives; nil on the in-memory fallback.
    let storeDirectory: URL?

    private static func openStore() -> StoreBootstrap.Opened {
        // Both UI-test hooks and the real open live in `StoreBootstrap`. The
        // throwaway store is deliberately NOT encrypted here: that is what
        // keeps a simulator run away from the user's App Group Keychain. The
        // production directory stays a closure so THIS open does not resolve
        // the container on a throwaway launch — the initializer still resolves
        // it further down for `syncController.stateStoreURL`, so the saving is
        // local to the store open, not to the launch.
        StoreBootstrap.open(
            StoreBootstrap.request(),
            configuration: StoreBootstrap.Configuration(
                productionDirectory: {
                    SharedStorageLocation.storeDirectory(appGroupID: SharedInbox.appGroupID)
                },
                keychainAccessGroup: KeychainPassphraseStore.iosSharedAccessGroup,
                throwawayIsEncrypted: false,
                throwawayDirectoryPrefix: "gancho-ios-uitest-store"))
    }

    /// Full first-party store surface, downcast once from `store`; nil on the
    /// in-memory fallback, in which case boards/search/snippets degrade to
    /// no-ops VISIBLY (`storageIsEphemeral` already drives the warning banner).
    /// Feature code reaches every capability through this instead of downcasting
    /// to the concrete class at each call site.
    let full: (any FullClipStore)?
    /// Narrow concrete handle kept ONLY to construct in-module engines
    /// (`GanchoArchive`, `RetentionEngine`, `TierEnforcement`) and to reach the
    /// sync-internal tombstone list — none of which belong in a client facet.
    let grdbForEngines: GRDBClipboardStore?

    /// True when the durable store failed to open and the app fell back to
    /// memory — captures won't survive relaunch, so the list warns the user.
    var storageIsEphemeral: Bool { !store.isDurable }

    /// Content-free log of recent operational issues, shown in the Privacy
    /// Center for support — never any clip text.
    let diagnostics = DiagnosticLog()
    /// Bytes by folder name of the archived stores the Privacy Center can delete.
    /// The names stay in memory: never log or show them.
    var offeredArchives: [String: Int64] = [:]
    @ObservationIgnored var archiveRefreshGeneration = 0
    /// One archived-copies delete at a time, however often it is tapped.
    var archiveActionInFlight = false
    private var recordedStorageHealth = false
    private var recordedKeychainGroupContradiction = false

    /// Record the ephemeral-store condition once (the worst issue — data loss).
    func recordStorageHealthIfNeeded() {
        recordKeychainGroupContradictionIfNeeded()
        guard storageIsEphemeral, !recordedStorageHealth else { return }
        recordedStorageHealth = true
        diagnostics.record(
            String(localized: "Storage"),
            String(localized: "Couldn’t open secure storage — running in memory."))
    }

    /// Report a signed access group the build-time guess would have missed.
    ///
    /// Without this the condition is invisible: the app keeps working, because
    /// it resolved the group the OS actually granted, while the value the build
    /// wrote points somewhere else. Saying so once is what turns "the keyboard
    /// cannot see my clips" into something diagnosable. Names no group and no
    /// prefix — an access group is account-identifying.
    private func recordKeychainGroupContradictionIfNeeded() {
        guard
            KeychainPassphraseStore.iosSharedAccessGroupResolution.contradictedBuildSetting,
            !recordedKeychainGroupContradiction
        else { return }
        recordedKeychainGroupContradiction = true
        diagnostics.record(
            String(localized: "Storage"),
            String(
                localized:
                    "This build’s team prefix doesn’t match the signed one; using the signed one."))
    }

    /// Export a portable `.ganchoarchive` of the history (minus detector-flagged
    /// sensitive clips) to a temp dir for the system exporter to move into
    /// Files. Same format macOS reads/writes — device-to-device migration, no
    /// lock-in, never auto-uploaded.
    func makeBackupArchive() async -> URL? {
        guard let grdb = grdbForEngines else { return nil }
        await commitPendingDeletions()
        // Stage in a per-export directory so a cancelled export can never
        // delete a newer export's archive while keeping the user-visible name.
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-backup-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let dir = staging.appendingPathComponent("gancho-backup.ganchoarchive", isDirectory: true)
        // Detector-flagged secrets never leave the encrypted store via backup:
        // they carry a short expiry precisely so they don't persist, and an
        // archive in Files is permanent plaintext.
        guard
            (try? await GanchoArchive.export(
                from: grdb, to: dir, options: .init(excludeSensitive: true),
                replacement: .replaceExisting)) != nil
        else {
            try? FileManager.default.removeItem(at: staging)
            return nil
        }
        return dir
    }

    /// Starts on the model, so the question about older clips still arrives
    /// after Settings closes.
    func restoreBackup(from url: URL) {
        guard !backupRestore.isBusy else { return }
        let store = grdbForEngines
        let policy = RetentionPolicy.load(from: SharedCapture.preferences)
        Task {
            // A restore skips content the store already holds, hidden rows too.
            await commitPendingDeletions()
            await backupRestore.begin(url, in: store) { grdb in
                try await Self.accessing(url) {
                    try await GanchoArchive.inspectRestore(from: url, into: grdb, policy: policy)
                }
            } restore: { grdb in
                try await Self.accessing(url) {
                    try await GanchoArchive.restore(from: url, into: grdb)
                }
            }
            if backupRestore.pending == nil { await finishBackupRestore(from: url) }
        }
    }

    func confirmBackupRestore(from url: URL, protection: GanchoArchive.RestoreProtection) {
        let store = grdbForEngines
        let policy = RetentionPolicy.load(from: SharedCapture.preferences)
        Task {
            await commitPendingDeletions()
            await backupRestore.confirm(in: store) { grdb in
                try await Self.accessing(url) {
                    try await GanchoArchive.restore(
                        from: url, into: grdb, protection: protection, policy: policy)
                }
            }
            await finishBackupRestore(from: url)
        }
    }

    private func finishBackupRestore(from url: URL) async {
        #if DEBUG
            BackupRestoreUITestFixture.discard(url)
        #endif
        guard case .restored = backupRestore.outcome else {
            diagnostics.record(
                String(localized: "Backup"), String(localized: "A backup couldn’t be restored."))
            return
        }
        await refreshBoards()
        await search()
        reloadWidgets()
        refreshSpotlight()
        syncController.syncNow()
    }

    private static func accessing<Value: Sendable>(
        _ url: URL, _ work: () async throws -> Value
    ) async throws -> Value {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try await work()
    }

    /// Metadata-only refresh — safe on every activation, never alerts.
    func refreshHints() async {
        hints = await source.hints()
        #if DEBUG
            if let pinned = Self.uiTestPinnedHints(changeCount: hints.changeCount) {
                hints = pinned
            }
        #endif
        await search()
    }

    /// The user-initiated read (system paste transparency applies).
    func saveClipboard() async {
        await handleIntentionalReads([source.captureNow()])
    }

    /// Resolved once: launch arguments cannot change after launch.
    private static let saveNoteLifetime = saveNoteLifetime()
    private static let recentPasteSaveWindow = recentPasteSaveWindow()

    private func offerOpen(_ clip: ClipItem, changeCount: Int) {
        recentPasteSaveTask?.cancel()
        let window = Self.recentPasteSaveWindow
        recentPasteSave = RecentPasteSave(
            clipID: clip.id, changeCount: changeCount, savedAt: .now, window: window)
        recentPasteSaveTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(window))
            guard !Task.isCancelled else { return }
            recentPasteSave = nil
            recentPasteSaveTask = nil
        }
    }

    /// The card's Open: the saved clip's detail, by the deep-link path.
    func openRecentPasteSave() {
        guard let save = recentPasteSave else { return }
        Task {
            if let listed = captures.first(where: { $0.id == save.clipID }) {
                deepLinkClip = listed
            } else if let stored = try? await full?.item(id: save.clipID) {
                deepLinkClip = stored
            }
        }
    }

    private func flashNote(_ text: String, kind: CaptureStatusNote.Kind) {
        saveNoteTask?.cancel()
        saveNote = CaptureStatusNote(text: text, kind: kind)
        kind.haptic.play()
        // The note is a transient overlay VoiceOver won't focus on its own; speak
        // it so a blind user gets the same confirmation a sighted one sees.
        UIAccessibility.post(notification: .announcement, argument: text)
        saveNoteTask = Task { @MainActor in
            try? await Task.sleep(for: Self.saveNoteLifetime)
            guard !Task.isCancelled else { return }
            saveNote = nil
            saveNoteTask = nil
        }
    }

    private enum InboxDrainEvent {
        case insertedNew
        case insertedExisting
        case skippedOversized
    }

    private enum PersistResult {
        case saved(ClipIngestionCoordinator.Outcome)
        case oversized
        case failed
    }

    @MainActor
    private final class InboxDrainFlags {
        var sawNew = false
        var sawExisting = false
        var sawOversized = false

        func record(_ event: InboxDrainEvent) {
            switch event {
            case .insertedNew: sawNew = true
            case .insertedExisting: sawExisting = true
            case .skippedOversized: sawOversized = true
            }
        }
    }

    /// Captures handed over by the share extension through the App Group.
    /// The extension already classified (tier 0); reuse its verdict.
    func drainSharedInbox() async {
        // No key or App Group means no reachable inbox, not a failed share.
        guard store.isDurable, let inboxStore = store as? any InboxClipIngesting,
            let key = try? StoreContentKey.load(
                keychainAccessGroup: KeychainPassphraseStore.iosSharedAccessGroup),
            let inbox = SharedInbox.inAppGroup(key: key)
        else { return }
        let flags = InboxDrainFlags()
        do {
            let summary = try await inboxDrainer.drain(inbox) { [weak self] delivery in
                guard let self else { throw CancellationError() }
                try await self.ingestInbox(delivery, store: inboxStore, flags: flags)
            }
            reportInboxDrain(summary)
            if !summary.isBusy, (try? inbox.hasPendingFiles()) == false {
                _ = try? await inboxStore.pruneInboxReceipts(
                    committedBefore: Date(timeIntervalSinceNow: -InboxReceiptRetention.lifetime))
            }
        } catch is CancellationError {
            // No acknowledgement: the next foreground activation retries.
        } catch {
            diagnostics.record(
                String(localized: "Sharing"),
                String(localized: "Shared items could not be saved and were kept for later."))
        }
    }

    /// Flashes as each item lands, not after its enrichment; the flags only
    /// keep a later "Saved" from replacing "Too large to save".
    private func noteInboxDrain(_ event: InboxDrainEvent, flags: InboxDrainFlags) {
        flags.record(event)
        if flags.sawOversized {
            flashNote(String(localized: "Too large to save"), kind: .limit)
        } else if flags.sawNew {
            flashNote(String(localized: "Saved"), kind: .success)
        } else if flags.sawExisting {
            flashNote(String(localized: "Already in your history"), kind: .success)
        }
    }

    private func reportInboxDrain(_ summary: SharedInboxDrainer.Report) {
        if summary.poisoned > 0 {
            diagnostics.record(
                String(localized: "Sharing"),
                String(localized: "Couldn’t read a shared item, so it was discarded."))
        }
        if summary.deferred > 0 {
            diagnostics.record(
                String(localized: "Sharing"),
                String(localized: "A shared item wasn’t readable yet and was kept for later."))
        }
        if summary.failed > 0 {
            diagnostics.record(
                String(localized: "Sharing"),
                String(localized: "Shared items could not be saved and were kept for later."))
        }
        if summary.undeletable > 0 {
            diagnostics.record(
                String(localized: "Sharing"),
                String(localized: "A shared item couldn’t be cleared and may arrive again."))
        }
    }

    private func ingestInbox(
        _ delivery: SharedInbox.Delivery, store: any InboxClipIngesting, flags: InboxDrainFlags
    ) async throws {
        await commitPendingDeletions()
        let configuration = ingestionConfiguration(precomputedKind: delivery.prepared.kind)
        let result = try await ingestionCoordinator.ingestInbox(
            delivery, configuration: configuration, store: store,
            syncEngine: syncController.engine)
        switch result {
        case .inserted(let outcome):
            await finishInbox(
                outcome, delivery, flags: flags,
                event: outcome.isNew ? .insertedNew : .insertedExisting)
        case .replayed(let outcome?):
            // A widget, an intent or the keyboard stored it first; it is still news here.
            await finishInbox(outcome, delivery, flags: flags, event: .insertedNew)
        case .replayed(nil):
            break
        case .skippedOversized:
            try? await full?.recordPrivateSkippedCapture(
                isProtected: false, count: 1, at: delivery.prepared.capture.capturedAt)
            diagnostics.record(
                String(localized: "Sharing"),
                String(localized: "Skipped a shared item larger than the capture limit."))
            noteInboxDrain(.skippedOversized, flags: flags)
        }
    }

    private func finishInbox(
        _ outcome: ClipIngestionCoordinator.Outcome, _ delivery: SharedInbox.Delivery,
        flags: InboxDrainFlags, event: InboxDrainEvent
    ) async {
        let isNews = InboxAnnouncements(defaults: defaults).claim(delivery.id)
        if isNews {
            await presentIngestion(
                outcome, capture: delivery.prepared.capture, scheduleEnrichment: false)
        }
        if let choices = delivery.prepared.choices {
            await applyShareChoices(choices, to: outcome.item, isNew: outcome.isNew)
        }
        if isNews { noteInboxDrain(event, flags: flags) }
        await enrichInbox(outcome)
    }

    /// The share sheet's title, boards and pin, through the same paths as the
    /// app's own controls (membership and pins sync), and safe to repeat.
    private func applyShareChoices(
        _ choices: SharedInbox.ShareChoices, to item: ClipItem, isNew: Bool
    ) async {
        await refreshBoards()
        let plan = ShareChoicesPlan(choices, existing: boards, item: item, isNew: isNew)
        if let title = plan.title { _ = await updateClipTitle(item, title: title) }
        if plan.pins { await togglePin(item) }
        if let name = plan.newBoardName { _ = await createBoard(named: name, filing: item) }
        for board in plan.boards { await setBoardMembership(item, board: board, member: true) }
    }

    /// Keep the inbox file until post-commit work has run. A crash before this
    /// returns leaves the receipt and sealed file for a safe replay.
    private func enrichInbox(_ outcome: ClipIngestionCoordinator.Outcome) async {
        guard !outcome.enrichment.isEmpty, let full else { return }
        let syncEngine: (any SyncEngine)? =
            syncController.isEnabled ? syncController.engine : nil
        await enrichmentScheduler.run(copiedAt: outcome.item.createdAt) {
            await ingestionCoordinator.enrich(
                outcome, store: full, syncEngine: syncEngine
            ) {
                await self.search()
            }
        }
    }

    /// UIPasteControl handoff: the system mediates the tap, so this path
    /// never shows an alert. Providers carry text, URLs, or images.
    func ingest(providers: [NSItemProvider]) {
        Task { await handleIntentionalReads(source.capture(providers: providers)) }
    }

    /// The same save, awaited: the first row it landed on, nil when nothing was saved.
    func ingestAwaitingRow(providers: [NSItemProvider]) async -> ClipItem? {
        await handleIntentionalReads(source.capture(providers: providers)).first?.item
    }

    /// Persists every captured item, then shows one note for the whole paste so
    /// a later item never overwrites an earlier item's result.
    @discardableResult
    private func handleIntentionalReads(
        _ reads: [IntentionalCaptureRead.Result]
    ) async
        -> [ClipIngestionCoordinator.Outcome]
    {
        var saved: [ClipIngestionCoordinator.Outcome] = []
        var failedWrites = 0
        var oversizedWrites = 0
        var savedChangeCount: Int?
        for read in reads {
            guard case .captured(let capture, let changeCount) = read else { continue }
            switch await persist(capture) {
            case .saved(let outcome):
                saved.append(outcome)
                savedChangeCount = changeCount
            case .oversized:
                oversizedWrites += 1
            case .failed:
                failedWrites += 1
            }
        }
        // The capture card's "Saved" state follows a durable write, never the tap.
        if let savedChangeCount {
            lastCapturedChangeCount = savedChangeCount
            if let first = saved.first { offerOpen(first.item, changeCount: savedChangeCount) }
            await refreshHints()
        }
        flashIntentionalReadOutcome(
            reads: reads, saved: saved, oversizedWrites: oversizedWrites,
            failedWrites: failedWrites)
        return saved
    }

    private func flashIntentionalReadOutcome(
        reads: [IntentionalCaptureRead.Result],
        saved: [ClipIngestionCoordinator.Outcome],
        oversizedWrites: Int,
        failedWrites: Int
    ) {
        if reads.contains(.refused) {
            flashNote(
                String(localized: "This clipboard item cannot be saved for privacy reasons."),
                kind: .failure)
        } else if oversizedWrites > 0 {
            flashNote(String(localized: "Too large to save"), kind: .limit)
        } else if failedWrites > 0 {
            flashNote(String(localized: "Couldn’t save the clipboard. Try again."), kind: .failure)
        } else if reads.contains(.unavailable) {
            flashNote(
                String(localized: "Couldn’t read the clipboard. Try pasting again."), kind: .failure
            )
        } else if saved.contains(where: \.isNew) {
            flashNote(String(localized: "Saved"), kind: .success)
        } else if !saved.isEmpty {
            flashNote(String(localized: "Already in your history"), kind: .success)
        } else {
            flashNote(String(localized: "The clipboard is empty."), kind: .failure)
        }
    }

    /// Stores one capture and confirms it.
    @discardableResult
    private func ingest(_ capture: PasteboardCapture) async -> Bool {
        switch await persist(capture) {
        case .saved(let outcome):
            flashNote(
                outcome.isNew
                    ? String(localized: "Saved") : String(localized: "Already in your history"),
                kind: .success)
            return true
        case .oversized:
            flashNote(String(localized: "Too large to save"), kind: .limit)
            return false
        case .failed:
            return false
        }
    }

    /// Saves text read from an image as a new clip, only on an explicit tap.
    func saveTextAsClip(_ text: String) async -> Bool {
        await ingest(PasteboardCapture(text: text))
    }

    /// The durable write plus its side effects.
    private func persist(_ capture: PasteboardCapture) async -> PersistResult {
        await commitPendingDeletions()
        let configuration = ingestionConfiguration(precomputedKind: nil)
        // Same boundary as macOS — the insert, not the end of `ingest`, which
        // also awaits the sync enqueue. The two platforms have to stop at the
        // same place or the shared budget compares different spans.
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
            try? await full?.recordPrivateSkippedCapture(
                isProtected: false, count: 1, at: capture.capturedAt)
            diagnostics.record(
                String(localized: "Capture"),
                String(localized: "Skipped a copied clip larger than the capture limit."))
            return .oversized
        } catch {
            return .failed
        }
        await presentIngestion(outcome, capture: capture)
        return .saved(outcome)
    }

    private func ingestionConfiguration(
        precomputedKind: ClipContentKind?
    ) -> ClipIngestionCoordinator.Configuration {
        retrySecretExceptionKeyIfLocked()
        return ClipIngestionCoordinator.Configuration(
            sensitiveLifetime: RetentionPolicy.load(from: SharedCapture.preferences)
                .sensitiveLifetime,
            detectSecrets: intelligence.detectSecrets,
            precomputedKind: precomputedKind,
            tier: tier,
            intelligence: intelligence,
            sourceDeviceName: PlatformDeviceProvenance.currentDeviceName())
    }

    /// Side effects of a durable write; the caller owns the user-facing note.
    private func presentIngestion(
        _ outcome: ClipIngestionCoordinator.Outcome, capture: PasteboardCapture,
        scheduleEnrichment: Bool = true
    ) async {
        try? await full?.recordPrivateCapture(
            sourceAppBundleID: capture.sourceAppBundleID,
            count: 1,
            at: capture.capturedAt)
        // Bounded like every other load — search() pulls the first page only.
        await search()
        reloadWidgets()
        // Surface the just-captured clip as "ready to paste" (masked if
        // sensitive) on the Dynamic Island / lock screen.
        clipActivity.show(outcome.item, sync: ClipSyncBadge(syncStatus, for: outcome.item))
        if scheduleEnrichment { enrich(outcome) }
    }

    /// On-device enrichment of a clip captured ON this iPhone — Apple
    /// Intelligence titles, OCR, and semantic embeddings — so an iOS capture is
    /// as rich as one synced from the Mac. Never blocks capture (utility
    /// priority); the shared `EnrichmentPlan` gates it (Pro + non-sensitive +
    /// per-stage toggles). Enriched fields that ride the clip record sync; the
    /// embedding stays device-local.
    private func enrich(_ outcome: ClipIngestionCoordinator.Outcome) {
        guard !outcome.enrichment.isEmpty, let full else { return }
        let syncEngine: (any SyncEngine)? =
            syncController.isEnabled ? syncController.engine : nil
        Task(priority: .utility) { [enrichmentScheduler] in
            // Bounded, same as macOS: iOS captures on intent rather than on
            // every copy, but a drained share-extension inbox arrives as a
            // burst and would otherwise start one model session per item.
            await enrichmentScheduler.run(copiedAt: outcome.item.createdAt) {
                await ingestionCoordinator.enrich(
                    outcome,
                    store: full,
                    syncEngine: syncEngine
                ) {
                    await self.search()  // surface the new title without a manual refresh
                }
            }
        }
    }
}

/// One transient status note on the capture screen: its text and what kind of
/// outcome it reports.
struct CaptureStatusNote: Equatable {
    enum Kind: Equatable {
        case success, limit, failure
    }

    let text: String
    let kind: Kind
}
