import Foundation
import GanchoKit
import Observation

/// One backup restore: check, question, restore. The app model owns it, so
/// closing Settings never drops a restore or its question.
@MainActor
@Observable
public final class BackupRestoreSession {
    /// A checked backup waiting for the person to decide about its at-risk clips.
    public struct Pending: Identifiable, Sendable {
        public let id = UUID()
        public let url: URL
        public let inspection: GanchoArchive.RestoreInspection
    }

    public enum Outcome: Sendable, Equatable {
        case restored(GanchoArchive.RestoreSummary)
        case failed
    }

    public private(set) var pending: Pending?
    public private(set) var outcome: Outcome?
    private var isRunning = false

    public init() {}

    public var isBusy: Bool { isRunning || pending != nil }

    /// Restores right away when nothing is at risk; otherwise leaves `pending` set.
    /// Does nothing while another restore is busy, and fails when the history
    /// itself could not be opened.
    public func begin<Store: Sendable>(
        _ url: URL,
        in store: Store?,
        inspect: (Store) async throws -> GanchoArchive.RestoreInspection,
        restore: (Store) async throws -> GanchoArchive.RestoreSummary
    ) async {
        guard !isBusy else { return }
        guard let store else {
            outcome = .failed
            return
        }
        isRunning = true
        outcome = nil
        defer { isRunning = false }
        do {
            let inspection = try await inspect(store)
            if inspection.atRiskProtectable > 0 {
                pending = Pending(url: url, inspection: inspection)
            } else {
                outcome = .restored(try await restore(store))
            }
        } catch {
            outcome = .failed
        }
    }

    /// Runs the restore the person confirmed. Returns `false` when skipped
    /// because a restore is already running.
    @discardableResult
    public func confirm<Store: Sendable>(
        in store: Store?,
        restore: (Store) async throws -> GanchoArchive.RestoreSummary
    ) async -> Bool {
        guard !isRunning else { return false }
        pending = nil
        guard let store else {
            outcome = .failed
            return true
        }
        isRunning = true
        defer { isRunning = false }
        do { outcome = .restored(try await restore(store)) } catch { outcome = .failed }
        return true
    }

    public func cancel() { pending = nil }
}
