import Foundation

/// Owns everything about keeping the curated-Library Spotlight domain fresh —
/// the state that used to be spread across `AppModel` as `refreshSpotlight`,
/// `startStoreChangeReconcilers`, and `reconcileSpotlightNow`, plus the
/// duplicate reconcile inlined in the launch maintenance task. One type now
/// holds the bus subscription, the debounce, and the single reconcile worker,
/// so the "donate curation to Spotlight" policy lives in one place the package
/// can unit-test — a step of the ongoing AppModel-facade extraction.
///
/// The reconcile itself is injected as a closure: the coordinator never sees
/// the store or the toggle, only "run the reconcile for the current state and
/// tell me whether it landed." The shell wires that closure to
/// `LibrarySpotlightService`; tests wire a counter. The reconcile is always a
/// full recompute-and-replace, so the coordinator never needs to know WHAT
/// changed — only that something relevant did.
///
/// At most one reconcile runs and one waits, so the newest state lands last and
/// a burst costs one extra pass. A pass the index never answers stops holding
/// the next one after `passLimit`; if it lands late, another pass follows it.
@MainActor
public final class SpotlightCoordinator {
    /// The reconcile outcome the shell reports back: `nil` when there is no
    /// store yet (skip silently — not an error), `true` when the donation
    /// landed, `false` when the index write failed and the shell should note
    /// it. Kept off the coordinator so donation stays the shell's concern.
    public typealias ReconcileResult = Bool?

    private let coalescer: StoreChangeCoalescer
    private let reconcile: @MainActor () async -> ReconcileResult
    private let onFailure: @MainActor () -> Void
    private var task: Task<Void, Never>?
    private let passLimit: Duration
    private var worker: Task<Void, Never>?
    private var needsPass = false
    private var passesStarted = 0
    /// Since the last pass that landed in time.
    private(set) var passesAbandoned = 0

    /// No defaulted closures on purpose: a `@MainActor` initializer cannot
    /// carry them without an isolation clash, so the shells and the tests pass
    /// the coalescer and failure sink explicitly. `SpotlightCoordinator.defaultCoalescer` is the shared one.
    public init(
        coalescer: StoreChangeCoalescer,
        reconcile: @escaping @MainActor () async -> ReconcileResult,
        onFailure: @escaping @MainActor () -> Void,
        passLimit: Duration = .seconds(10)
    ) {
        self.coalescer = coalescer
        self.reconcile = reconcile
        self.onFailure = onFailure
        self.passLimit = passLimit
    }

    /// The production debounce window — shared so the shell and tests that want
    /// real timing agree on one value. `nonisolated`, and it passes `sleep`
    /// EXPLICITLY rather than through `StoreChangeCoalescer`'s defaulted
    /// argument: a defaulted closure argument evaluated where the caller is
    /// `@MainActor` is what trips "default argument cannot be both main
    /// actor-isolated and nonisolated", so the production path uses no defaults.
    nonisolated public static var defaultCoalescer: StoreChangeCoalescer {
        StoreChangeCoalescer(window: .milliseconds(300), sleep: { try await Task.sleep(for: $0) })
    }

    /// Which coalesced changes make the curated Spotlight set stale. Snippets
    /// and pins ARE the donated set, so any `curation` change matters; a clip
    /// edit or delete (`clips`) can change or remove a donated row. Board-only
    /// and capture-only bursts never touch the curated domain, so they are
    /// skipped — this predicate is the whole "react to the right mutations" rule.
    static func reactsTo(_ batch: StoreChangeBatch) -> Bool {
        batch.contains(.curation) || batch.contains(.clips)
    }

    /// Subscribe to the bus and reconcile once per relevant debounced burst.
    /// Runs at utility priority off every interaction path; a 50-clip batch
    /// delete collapses (via the coalescer) into a single reconcile.
    /// Returns the owned task so a caller can await its termination after stop
    /// or replacement; callers that only start observation can ignore it.
    @discardableResult
    public func start(subscribingTo bus: StoreChangeBus) -> Task<Void, Never> {
        task?.cancel()
        let stream = bus.subscribe()
        let coalescer = self.coalescer
        let subscription = Task(priority: .utility) { [weak self] in
            for await batch in coalescer.batches(of: stream) {
                guard let self else { return }
                guard Self.reactsTo(batch) else { continue }
                await self.reconcileNow()
            }
        }
        task = subscription
        return subscription
    }

    /// Asks for a pass over the current state. One asked for while another runs
    /// starts after it and reads the state then.
    public func requestReconcile() {
        needsPass = true
        guard worker == nil else { return }
        worker = Task(priority: .utility) {
            while needsPass {
                needsPass = false
                await runPass()
            }
            worker = nil
        }
    }

    /// Asks for a pass and waits for it. The launch maintenance and the bus both
    /// come through here, so their index writes never overlap.
    public func reconcileNow() async {
        requestReconcile()
        await worker?.value
    }

    /// Waits for the passes asked for so far, or until the caller is cancelled.
    public func waitUnlessCancelled() async {
        await worker?.valueUnlessCancelled()
    }

    private func runPass() async {
        passesStarted += 1
        let number = passesStarted
        var isSettled = false
        let pass = Task(priority: .utility) {
            let landed = await reconcile()
            guard !isSettled else {
                // Abandoned: its late write may have undone a newer pass.
                if passesStarted > number { requestReconcile() }
                return
            }
            isSettled = true
            if landed == true { passesAbandoned = 0 }
            if landed == false { onFailure() }  // nil: no store yet
        }
        let wait = Task { await pass.valueUnlessCancelled() }
        // Longer after each abandoned pass, so an index that is only slow catches up.
        let limit = passLimit * (1 + passesAbandoned)
        let timer = Task {
            try? await Task.sleep(for: limit)
            wait.cancel()
        }
        await wait.value
        timer.cancel()
        guard !isSettled else { return }
        isSettled = true
        passesAbandoned += 1
        onFailure()
    }

    /// Stop reacting to the bus (the shell tears the coordinator down). Safe to
    /// call more than once.
    public func stop() {
        task?.cancel()
        task = nil
    }

    deinit { task?.cancel() }
}
