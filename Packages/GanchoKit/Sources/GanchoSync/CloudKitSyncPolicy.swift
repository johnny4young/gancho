import CloudKit
import GanchoKit

/// Pure classification for CloudKit failures. Keeping policy out of the live
/// adapter makes every recovery branch deterministic and testable without an
/// account, container, or network connection.
enum CloudKitSyncPolicy {
    enum FailedSaveRecovery: Equatable, Sendable {
        case resolveConflict
        case recreateZone
        case pauseForQuota
        case deferToEngine
    }

    /// The person deleted Gancho's data in iCloud settings, so nothing may be
    /// uploaded again until they ask. An unknown future reason counts too:
    /// stopping costs a tap, while an upload can't be taken back.
    static func isPurge(_ reason: CKDatabase.DatabaseChange.Deletion.Reason) -> Bool {
        switch reason {
        case .deleted, .encryptedDataReset: return false
        case .purged: return true
        @unknown default: return true
        }
    }

    static func isPurge(_ error: any Error) -> Bool {
        guard let error = error as? CKError else { return false }
        return error.code == .userDeletedZone
            || error.partialErrorsByItemID?.values.contains { isPurge($0) } == true
    }

    static func isMissingZone(_ error: Error) -> Bool {
        guard let ckError = error as? CKError else { return false }
        switch ckError.code {
        case .zoneNotFound:
            return true
        case .partialFailure:
            guard let partial = ckError.partialErrorsByItemID?.values, !partial.isEmpty else {
                return false
            }
            return partial.allSatisfy { error in
                (error as? CKError)?.code == .zoneNotFound
            }
        default:
            return false
        }
    }

    static func interruption(for error: Error) -> SyncInterruption {
        guard let ckError = error as? CKError else { return .unknown }
        switch ckError.code {
        case .notAuthenticated: return .notSignedIn
        case .networkUnavailable, .networkFailure: return .offline
        case .quotaExceeded: return .iCloudFull
        default: return .unknown
        }
    }

    /// A delete of a record iCloud no longer has is done: another device, or
    /// an earlier attempt, already removed it.
    static func deletionIsComplete(for code: CKError.Code) -> Bool {
        code == .unknownItem
    }

    static func failedSaveRecovery(for code: CKError.Code) -> FailedSaveRecovery {
        switch code {
        case .serverRecordChanged: return .resolveConflict
        case .zoneNotFound: return .recreateZone
        case .quotaExceeded: return .pauseForQuota
        default: return .deferToEngine
        }
    }
}
