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
    /// Does nothing while another restore is busy.
    public func begin(
        _ url: URL,
        inspect: () async throws -> GanchoArchive.RestoreInspection,
        restore: () async throws -> GanchoArchive.RestoreSummary
    ) async {
        guard !isBusy else { return }
        isRunning = true
        outcome = nil
        defer { isRunning = false }
        do {
            let inspection = try await inspect()
            if inspection.atRiskProtectable > 0 {
                pending = Pending(url: url, inspection: inspection)
            } else {
                outcome = .restored(try await restore())
            }
        } catch {
            outcome = .failed
        }
    }

    /// Runs the restore the person confirmed.
    public func confirm(
        restore: () async throws -> GanchoArchive.RestoreSummary
    ) async {
        guard !isRunning else { return }
        isRunning = true
        pending = nil
        defer { isRunning = false }
        do { outcome = .restored(try await restore()) } catch { outcome = .failed }
    }

    public func cancel() { pending = nil }
}
