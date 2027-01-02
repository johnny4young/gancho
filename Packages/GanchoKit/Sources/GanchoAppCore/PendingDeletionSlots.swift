import Foundation
import GanchoKit

extension DeletionCoordinator {
    public enum FreeSlot: Sendable { case pin, snippet }

    /// A clip waiting for Undo still holds its free-tier slot. When one of them
    /// holds a `slot`, this closes every undo window so the action that needs it
    /// can be tried again. Returns whether it did.
    public func releaseSlot(
        _ slot: FreeSlot, in store: any ClipReading & SnippetStoring
    ) async -> Bool {
        guard hasPending else { return false }
        let holders: [ClipItem]?
        switch slot {
        case .pin: holders = try? await store.items(ids: Array(pendingIDs)).filter(\.isPinned)
        case .snippet: holders = try? await store.snippets()
        }
        guard let holders, holders.contains(where: { isPending($0.id) }) else { return false }
        await commitPending()
        return true
    }

    /// Runs `save`, and once more if it can take the slot of a snippet waiting
    /// for Undo.
    public func savingSnippet<Saved>(
        in store: any ClipReading & SnippetStoring, _ save: @MainActor () async throws -> Saved
    ) async throws -> Saved {
        do {
            return try await save()
        } catch SnippetDraftSaveError.freeLimitReached {
            guard await releaseSlot(.snippet, in: store) else {
                throw SnippetDraftSaveError.freeLimitReached
            }
            return try await save()
        }
    }
}

extension ClipCurationController {
    /// Toggles a pin, which may take the slot of a pinned clip waiting for Undo.
    @MainActor
    public func togglePin<Store>(
        _ item: ClipItem, tier: UserTier, store: Store, engine: any SyncEngine,
        deletions: DeletionCoordinator
    ) async -> PinOutcome
    where Store: ClipReading & ClipMutating & StoreStatsProviding & SnippetStoring {
        let outcome = await togglePin(item, tier: tier, store: store, engine: engine)
        guard outcome == .freeLimitReached, await deletions.releaseSlot(.pin, in: store) else {
            return outcome
        }
        return await togglePin(item, tier: tier, store: store, engine: engine)
    }

    /// Saves a snippet, which may take the slot of a snippet waiting for Undo.
    @MainActor
    public func promoteToSnippet<Store>(
        _ item: ClipItem, tier: UserTier, store: Store, deletions: DeletionCoordinator
    ) async -> SnippetOutcome where Store: ClipReading & SnippetStoring {
        let outcome = await promoteToSnippet(item, tier: tier, store: store)
        guard outcome == .freeLimitReached, await deletions.releaseSlot(.snippet, in: store) else {
            return outcome
        }
        return await promoteToSnippet(item, tier: tier, store: store)
    }
}
