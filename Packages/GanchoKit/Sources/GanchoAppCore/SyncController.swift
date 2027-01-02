import Foundation
import GanchoKit

/// Owns the iCloud sync engine LIFECYCLE for both app shells: the live
/// `SyncEngine` instance, the cached enablement flag, and the make/start/stop/
/// reset plumbing that used to be duplicated in `AppModel.configureSync` and
/// `IOSAppModel.configureSync`. The shells keep their own `@Observable` sync
/// STATUS state (`syncStatus`) and its UI mapping — this controller never
/// touches SwiftUI — and receive engine transitions through the injected
/// callbacks, so no view changes are needed.
///
/// The two shells had diverged only in platform-mechanical ways, all captured
/// as constructor dependencies so this is a behavior-preserving extraction, not
/// a merge:
/// - the state-file location (`stateStoreURL`): Application Support on macOS,
///   the App Group container on iOS;
/// - the store handle (`store`): the concrete GRDB store on macOS, the same
///   store downcast to `SyncLocalStore` on iOS — both `any SyncLocalStore`, and
///   both nil on the in-memory fallback (sync then stays a no-op);
/// - the status/idle mapping, which each shell wires to its own `syncStatus`.
///
/// Explicitly `@MainActor`: SwiftPM targets do not default to main-actor
/// isolation the way the app targets do, and every mutation here (the engine
/// swap, the enabled flag) races the UI otherwise.
@MainActor
public final class SyncController {
    /// The live engine the shells drive (`enqueue`/`enqueueDeletion`/…). A
    /// `NoopSyncEngine` until `configure(tier:optIn:)` arms the real adapter, and
    /// back to a `NoopSyncEngine` when enablement drops.
    public private(set) var engine: any SyncEngine = NoopSyncEngine()

    /// The cached enablement decision, read wherever a shell used to consult its
    /// `syncEnabled` flag to choose a sync-aware write (tombstone vs plain
    /// delete, whether to sweep pending deletions). Only `configure(tier:optIn:)`
    /// changes it, so it stays stable between reconfigurations exactly as the
    /// stored flag did.
    public var isEnabled: Bool { enabled }
    private var enabled = false

    /// nil on the in-memory fallback (no durable, sync-capable store), in which
    /// case `configure(tier:optIn:)` is a complete no-op — mirroring both shells'
    /// `guard let …` at the top of `configureSync`.
    private let store: (any SyncLocalStore)?
    private let stateStoreURL: URL
    private let iCloudAvailable: @Sendable () -> Bool
    private let hasCloudKitEntitlement: @Sendable () -> Bool
    private let makeEngine: EngineFactory

    /// Maps an engine status to the shell's UI (macOS `applySyncStatus`; iOS its
    /// inline mapping). Runs on the main actor: the make() closure hops through
    /// `Task { @MainActor in … }` exactly as the inlined code did. Set by the
    /// shell before the first `configure(tier:optIn:)` (Swift init ordering forbids a
    /// self-capturing closure in the shell's own stored-property init).
    public var onStatus: (@MainActor (SyncStatus) async -> Void)?

    /// The raw `syncStatus` while no engine runs: `.idle`, or the pause a purge
    /// left behind. Kept separate from `onStatus` on purpose: both shells assign
    /// it DIRECTLY, bypassing the status mapping's side effects (privacy events,
    /// refresh-on-settle) — routing it through `onStatus` would change behavior.
    public var onIdle: (@MainActor (SyncStatus) -> Void)?
    private var lastResting: SyncStatus = .idle

    /// Called on the main actor right before a live sync engine is constructed
    /// and started (when `SyncEnablement.shouldEnable` is true). Shells use this
    /// to promote an untouched fresh-install retention default before the first
    /// fetch can pull older history.
    public var onWillEnable: (@MainActor () -> Void)?

    /// Content-free sync-trouble sink handed to the live adapter, so fetch/apply
    /// failures surface in the shells' "Recent issues" log instead of vanishing.
    /// Set by the shell before the first `configure(tier:optIn:)`, like `onStatus`
    /// (Swift init ordering forbids referencing the shell's own stored log in
    /// its stored-property init).
    public var diagnostics: DiagnosticLog?

    /// Builds the engine `configure(tier:optIn:)` installs when sync is on. The
    /// platform composition root must inject its concrete transport; tests
    /// substitute a fake.
    public typealias EngineFactory =
        @MainActor (
            _ store: any SyncLocalStore,
            _ tier: UserTier,
            _ iCloudAvailable: Bool,
            _ hasCloudKitEntitlement: Bool,
            _ stateStore: SyncStateStore,
            _ onStatus: @escaping @Sendable (SyncStatus) -> Void,
            _ diagnostics: DiagnosticLog?,
            _ pollStateStore: SyncStateStore?
        ) -> any SyncEngine

    public init(
        store: (any SyncLocalStore)?,
        stateStoreURL: URL,
        iCloudAvailable: @escaping @Sendable () -> Bool = {
            FileManager.default.ubiquityIdentityToken != nil
        },
        hasCloudKitEntitlement: @escaping @Sendable () -> Bool,
        onStatus: (@MainActor (SyncStatus) async -> Void)? = nil,
        onIdle: (@MainActor (SyncStatus) -> Void)? = nil,
        onWillEnable: (@MainActor () -> Void)? = nil,
        makeEngine: @escaping EngineFactory
    ) {
        self.store = store
        self.stateStoreURL = stateStoreURL
        self.iCloudAvailable = iCloudAvailable
        self.hasCloudKitEntitlement = hasCloudKitEntitlement
        self.onStatus = onStatus
        self.onIdle = onIdle
        self.onWillEnable = onWillEnable
        self.makeEngine = makeEngine
    }

    /// Whether this device could sync if the person turned it on. The shells
    /// offer sync only where this holds.
    public func canSync(tier: UserTier) -> Bool {
        store != nil
            && SyncEnablement.canSync(
                tier: tier, iCloudAvailable: iCloudAvailable(),
                hasCloudKitEntitlement: hasCloudKitEntitlement())
    }

    /// Arms or disarms sync to match the current tier, account and opt-in,
    /// rebuilding only when the enablement decision flips — safe to call on
    /// launch and on every tier, account or opt-in change.
    public func configure(tier: UserTier, optIn: SyncOptIn) {
        reconfigure(tier: tier, optIn: optIn, removingState: false)
    }

    /// Like `configure`, for an answer the person gives now. Only a yes given
    /// here lets the engine upload past a purge that it can't date.
    public func answer(tier: UserTier, optIn: SyncOptIn) {
        reconfigure(
            tier: tier, optIn: optIn, removingState: false, isNewYes: optIn == .enabled)
    }

    /// Serializes engine handoffs: the previous engine stops and persisted state
    /// is removed (when asked) before the new engine starts.
    private var lifecycle: Task<Void, Never>?
    /// Monotonic token incremented on every engine swap so late status callbacks
    /// or deferred starts from retired engines are ignored.
    private var generation = 0

    /// Awaits every handoff scheduled so far.
    func settle() async {
        await lifecycle?.value
    }

    private func reconfigure(
        tier: UserTier, optIn: SyncOptIn, removingState: Bool, isNewYes: Bool = false
    ) {
        guard let store else {
            if removingState { Self.removeStateFiles(at: stateStoreURL) }
            return
        }
        let iCloud = iCloudAvailable()
        let entitled = hasCloudKitEntitlement()
        let enable = SyncEnablement.shouldEnable(
            tier: tier,
            optIn: optIn,
            iCloudAvailable: iCloud,
            hasCloudKitEntitlement: entitled)
        let forgetsRecords = hasRecordsToForget(after: optIn)
        let resting = restingStatus(tier: tier, optIn: optIn)
        guard enable != enabled || removingState || forgetsRecords else {
            if !enable, resting != lastResting { rest(resting) }
            return
        }
        enabled = enable
        generation += 1
        let currentGeneration = generation

        let previous = engine
        if enable {
            onWillEnable?()
            engine = makeEngine(
                store,
                tier,
                iCloud,
                entitled,
                .file(at: stateStoreURL),
                { [weak self] status in
                    Task { @MainActor in
                        guard let self, self.generation == currentGeneration else { return }
                        await self.onStatus?(status)
                    }
                },
                diagnostics,
                // The explicit pull's change tokens live beside the engine blob
                // (same directory, `.poll` suffix), so reset(tier:optIn:) wipes both.
                .file(at: SyncStateStore.pollURL(for: stateStoreURL)))
        } else {
            // Never the live adapter while sync is off: the shells keep enqueuing
            // into `engine`, and the adapter would open its transport to upload.
            engine = NoopSyncEngine()
        }
        let next = engine
        let handoff = Task { [stateStoreURL, lifecycle] in
            await lifecycle?.value
            await previous.stop()
            if forgetsRecords || removingState {
                await Self.startOver(
                    forgetting: forgetsRecords ? store : nil, stateURL: stateStoreURL)
            }
        }
        lifecycle = handoff
        if enable {
            Task {
                await handoff.value
                guard self.generation == currentGeneration else { return }
                if isNewYes { await next.approveUpload() }
                try? await next.start()
            }
        } else {
            rest(resting)
        }
    }

    private func rest(_ status: SyncStatus) {
        lastResting = status
        onIdle?(status)
    }

    private func restingStatus(tier: UserTier, optIn: SyncOptIn) -> SyncStatus {
        optIn == .pausedAfterPurge && canSync(tier: tier) ? .paused(.iCloudDataDeleted) : .idle
    }

    /// After a purge the records are gone from iCloud, so the next engine starts
    /// from nothing. A leftover checkpoint means an earlier cleanup did not finish.
    private func hasRecordsToForget(after optIn: SyncOptIn) -> Bool {
        optIn == .pausedAfterPurge
            && (enabled
                || [stateStoreURL, SyncStateStore.pollURL(for: stateStoreURL)]
                    .contains { FileManager.default.fileExists(atPath: $0.path) })
    }

    /// Forgets the records before their checkpoint: cut short in between, turning
    /// sync on finds the purge again instead of leaving clips out of iCloud.
    nonisolated private static func startOver(
        forgetting store: (any SyncLocalStore)?, stateURL: URL
    ) async {
        do {
            try await store?.forgetAllSyncFields()
            try await store?.forgetAllBoardSyncFields()
        } catch { return }
        removeStateFiles(at: stateURL)
    }

    nonisolated private static func removeStateFiles(at url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: SyncStateStore.pollURL(for: url))
    }

    /// Pull the latest from iCloud (and push pending) RIGHT NOW. The engine is
    /// push-driven on its own (`CKSyncEngine` auto-fetches when CloudKit
    /// notifies it of remote changes); the shells call this when a surface
    /// comes forward as a latency belt-and-braces — instant freshness, and
    /// catch-up for pushes missed while asleep. A no-op when sync is off.
    public func syncNow() {
        guard enabled else { return }
        let engine = engine
        let prior = lifecycle
        Task {
            await prior?.value
            try? await engine.start()
        }
    }

    /// User-triggered sync cycle (macOS "Force sync"; iOS pull-to-refresh).
    /// Awaits the cycle's kickoff so the iOS shell can chain its `refreshHints`
    /// after it, exactly as before; the macOS shell wraps it in a fire-and-forget
    /// `Task` to keep its synchronous call site.
    public func forceSync() async {
        let engine = engine
        await lifecycle?.value
        try? await engine.start()
    }

    /// Drop the persisted engine state and re-arm from scratch (the "reset &
    /// re-pull" affordance): the old engine stops before its state files are
    /// removed, and the new engine starts over the fresh state.
    public func reset(tier: UserTier, optIn: SyncOptIn) {
        reconfigure(tier: tier, optIn: optIn, removingState: true)
    }
}
