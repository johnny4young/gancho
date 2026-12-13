import Foundation
import GanchoKit

/// Coalesces bursts of external store-change signals (from `gancho` CLI or
/// `gancho mcp`) and `PRAGMA data_version` advances into one `.curation`
/// publication on `StoreChangeBus`, refreshing Library, Panel, and Spotlight.
@MainActor
public final class ExternalStoreChangeCoordinator {
    private let bus: StoreChangeBus
    private let coalesceWindow: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let readDataVersion: (@Sendable () async -> Int?)?
    private let onCoalescedChange: @MainActor () async -> Void
    private var pendingTask: Task<Void, Never>?
    private var dirty = false
    private var generation: UInt64 = 0
    private var lastObservedDataVersion: Int?

    public init(
        bus: StoreChangeBus,
        coalesceWindow: Duration = .milliseconds(250),
        sleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
        readDataVersion: (@Sendable () async -> Int?)? = nil,
        onCoalescedChange: @escaping @MainActor () async -> Void = {}
    ) {
        self.bus = bus
        self.coalesceWindow = coalesceWindow
        self.sleep = sleep
        self.readDataVersion = readDataVersion
        self.onCoalescedChange = onCoalescedChange
    }

    /// Seeds the `PRAGMA data_version` baseline once at startup (or after a
    /// store reopen) without publishing a refresh.
    public func seedBaseline() async {
        guard let readDataVersion, let version = await readDataVersion() else { return }
        if lastObservedDataVersion == nil {
            lastObservedDataVersion = version
        }
    }

    /// Resets the observed baseline when the underlying store connection is
    /// replaced.
    public func resetBaseline() {
        lastObservedDataVersion = nil
    }

    public func signalReceived() {
        dirty = true
        guard pendingTask == nil else { return }
        let gen = generation
        let window = coalesceWindow
        let sleep = self.sleep
        pendingTask = Task { [weak self] in
            defer {
                if let self, self.generation == gen {
                    self.pendingTask = nil
                    if self.dirty {
                        self.signalReceived()
                    }
                }
            }
            while let self, self.dirty, !Task.isCancelled, self.generation == gen {
                do {
                    try await sleep(window)
                } catch {
                    self.dirty = false
                    return
                }
                guard !Task.isCancelled, self.generation == gen else { return }
                self.dirty = false
                if let readDataVersion = self.readDataVersion {
                    guard let current = await readDataVersion() else { continue }
                    guard !Task.isCancelled, self.generation == gen else { return }
                    guard let previous = self.lastObservedDataVersion else {
                        self.lastObservedDataVersion = current
                        continue
                    }
                    guard current != previous else { continue }
                    self.lastObservedDataVersion = current
                }
                await self.onCoalescedChange()
                guard !Task.isCancelled, self.generation == gen else { return }
                self.bus.post(.curation)
            }
        }
    }

    /// Compares SQLite's per-connection `PRAGMA data_version` against the last
    /// value observed on this process's writer connection. The first call seeds
    /// the baseline without firing; any later advance means another connection
    /// committed a write and triggers a coalesced curation refresh.
    public func checkDataVersion(_ currentVersion: Int) {
        guard let previous = lastObservedDataVersion else {
            lastObservedDataVersion = currentVersion
            return
        }
        guard currentVersion != previous else { return }
        lastObservedDataVersion = currentVersion
        signalReceived()
    }

    public func stop() {
        generation &+= 1
        dirty = false
        pendingTask?.cancel()
        pendingTask = nil
    }
}
