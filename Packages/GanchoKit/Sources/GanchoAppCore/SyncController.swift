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
    private let prepareResumeAfterPurge:
        (@Sendable (SyncStateStore, SyncStateStore) throws -> Void)?
    private let makeEngine: EngineFactory

    /// Maps an engine status to the shell's UI (macOS `applySyncStatus`; iOS its
    /// inline mapping). Runs on the main actor: the make() closure hops through
    /// `Task { @MainActor in … }` exactly as the inlined code did. Set by the
    /// shell before the first `configure(tier:optIn:)` (Swift init ordering forbids a
    /// self-capturing closure in the shell's own stored-property init).
    public var onStatus: (@MainActor (SyncStatus) async -> Void)?

    /// The disable transition's raw `syncStatus = .idle`. Kept separate from
    /// `onStatus` on purpose: both shells' disable branch assigns `.idle`
    /// DIRECTLY, bypassing the status mapping's side effects (privacy events,
    /// refresh-on-settle) — routing it through `onStatus` would change behavior.
    public var onIdle: (@MainActor () -> Void)?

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
        onIdle: (@MainActor () -> Void)? = nil,
        prepareResumeAfterPurge: (@Sendable (SyncStateStore, SyncStateStore) throws -> Void)? = nil,
        makeEngine: @escaping EngineFactory
    ) {
        self.store = store
        self.stateStoreURL = stateStoreURL
        self.iCloudAvailable = iCloudAvailable
        self.hasCloudKitEntitlement = hasCloudKitEntitlement
        self.onStatus = onStatus
        self.onIdle = onIdle
        self.prepareResumeAfterPurge = prepareResumeAfterPurge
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
        reconfigure(tier: tier, optIn: optIn, removingState: false, resumingFromPurge: false)
    }

    /// Re-arms sync after CloudKit purged its zones, running the transport's
    /// resume journal preparation after stopping the previous engine.
    public func resumeAfterPurge(
        tier: UserTier,
        optIn: SyncOptIn,
        onPrepared: (@MainActor (Bool) -> Void)? = nil
    ) {
        reconfigure(
            tier: tier, optIn: optIn, removingState: false, resumingFromPurge: true,
            onPrepared: onPrepared)
    }

    private enum HandoffResult {
        case ready
        case failed(Int)
        case superseded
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
        tier: UserTier, optIn: SyncOptIn, removingState: Bool, resumingFromPurge: Bool,
        onPrepared: (@MainActor (Bool) -> Void)? = nil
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
        guard enable != enabled || removingState || (resumingFromPurge && enable) else { return }
        enabled = enable
        generation += 1
        let currentGeneration = generation

        let previous = engine
        let stateStore = SyncStateStore.file(at: stateStoreURL)
        let pollStateStore = SyncStateStore.file(
            at: SyncStateStore.pollURL(for: stateStoreURL))
        if enable {
            engine = makeEngine(
                store,
                tier,
                iCloud,
                entitled,
                stateStore,
                { [weak self] status in
                    Task { @MainActor in
                        guard let self, self.generation == currentGeneration else { return }
                        await self.onStatus?(status)
                    }
                },
                diagnostics,
                // The explicit pull's change tokens live beside the engine blob
                // (same directory, `.poll` suffix), so reset(tier:optIn:) wipes both.
                pollStateStore)
        } else {
            // Never the live adapter while sync is off: the shells keep enqueuing
            // into `engine`, and the adapter would open its transport to upload.
            engine = NoopSyncEngine()
        }
        let next = engine
        let prepare = resumingFromPurge && enable ? prepareResumeAfterPurge : nil
        let prepared = scheduleHandoff(
            previous: previous,
            removingState: removingState,
            stateStore: stateStore,
            pollStateStore: pollStateStore,
            prepare: prepare)
        if enable {
            let outcome = startEngine(
                next, after: prepared, generation: currentGeneration, onPrepared: onPrepared)
            lifecycle = Task { _ = await outcome.value }
        } else {
            lifecycle = Task { _ = await prepared.value }
            onIdle?()
        }
    }

    private func scheduleHandoff(
        previous: any SyncEngine,
        removingState: Bool,
        stateStore: SyncStateStore,
        pollStateStore: SyncStateStore,
        prepare: (@Sendable (SyncStateStore, SyncStateStore) throws -> Void)?
    ) -> Task<Bool, Never> {
        let prior = lifecycle
        let stateStoreURL = stateStoreURL
        return Task<Bool, Never> {
            await prior?.value
            await previous.stop()
            if removingState { Self.removeStateFiles(at: stateStoreURL) }
            guard let prepare else { return true }
            do {
                try prepare(stateStore, pollStateStore)
                return true
            } catch {
                return false
            }
        }
    }

    private func startEngine(
        _ next: any SyncEngine,
        after prepared: Task<Bool, Never>,
        generation currentGeneration: Int,
        onPrepared: (@MainActor (Bool) -> Void)?
    ) -> Task<HandoffResult, Never> {
        let outcome = Task<HandoffResult, Never> { @MainActor in
            let ready = await prepared.value
            guard self.generation == currentGeneration else { return .superseded }
            guard ready else {
                self.enabled = false
                self.generation += 1
                self.engine = NoopSyncEngine()
                await next.stop()
                return .failed(self.generation)
            }
            // Run before returning so callers awaiting `lifecycle` (`syncNow`/`forceSync`)
            // never start the engine before the shell persists `.enabled` and resets status.
            onPrepared?(true)
            return .ready
        }
        Task { @MainActor in
            switch await outcome.value {
            case .ready:
                guard self.generation == currentGeneration else { return }
                try? await next.start()
            case .failed(let failedGeneration):
                guard self.generation == failedGeneration else { return }
                await self.onStatus?(.failed(.unknown))
                guard self.generation == failedGeneration else { return }
                onPrepared?(false)
            case .superseded:
                break
            }
        }
        return outcome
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
        let currentGeneration = generation
        let prior = lifecycle
        Task {
            await prior?.value
            guard self.generation == currentGeneration, self.enabled else { return }
            try? await engine.start()
        }
    }

    /// User-triggered sync cycle (macOS "Force sync"; iOS pull-to-refresh).
    /// Awaits the cycle's kickoff so the iOS shell can chain its `refreshHints`
    /// after it, exactly as before; the macOS shell wraps it in a fire-and-forget
    /// `Task` to keep its synchronous call site.
    public func forceSync() async {
        guard enabled else { return }
        let engine = engine
        let currentGeneration = generation
        let prior = lifecycle
        await prior?.value
        guard generation == currentGeneration, enabled else { return }
        try? await engine.start()
    }

    /// Drop the persisted engine state and re-arm from scratch (the "reset &
    /// re-pull" affordance): the old engine stops before its state files are
    /// removed, and the new engine starts over the fresh state.
    public func reset(tier: UserTier, optIn: SyncOptIn) {
        reconfigure(tier: tier, optIn: optIn, removingState: true, resumingFromPurge: false)
    }
}
