import CloudKit
import GanchoKit

/// Pure classification for CloudKit failures. Keeping policy out of the live
/// adapter makes every recovery branch deterministic and testable without an
/// account, container, or network connection.
enum CloudKitSyncPolicy {
    enum ZoneDeletionReason: Equatable, Sendable {
        case deleted
        case purged
        case encryptedDataReset
        case unknown
    }

    enum ZoneDeletionAction: Equatable, Sendable {
        case resetAndRecreate
        case pauseForPurge
    }

    enum MissingZoneKind: Equatable, Sendable {
        case none
        case missing
        case userDeleted
    }

    enum FailedSaveRecovery: Equatable, Sendable {
        case resolveConflict
        case recreateZone
        case pauseForPurge
        case pauseForQuota
        case deferToEngine
    }

    static func zoneDeletionReason(
        from reason: CKDatabase.DatabaseChange.Deletion.Reason
    ) -> ZoneDeletionReason {
        switch reason {
        case .deleted: return .deleted
        case .purged: return .purged
        case .encryptedDataReset: return .encryptedDataReset
        @unknown default: return .unknown
        }
    }

    /// Fail closed: `.purged` and unknown future deletion reasons pause sync
    /// instead of silently re-uploading local history.
    static func zoneDeletionAction(for reason: ZoneDeletionReason) -> ZoneDeletionAction {
        switch reason {
        case .deleted, .encryptedDataReset: return .resetAndRecreate
        case .purged, .unknown: return .pauseForPurge
        }
    }

    /// Fail closed: prefer `.pauseForPurge` whenever a zone appears more than
    /// once in a database-change page with conflicting deletion reasons.
    static func mergeZoneDeletions(
        _ deletions: [(String, ZoneDeletionReason)]
    ) -> [String: ZoneDeletionReason] {
        Dictionary(
            deletions,
            uniquingKeysWith: { first, second in
                zoneDeletionAction(for: first) == .pauseForPurge ? first : second
            })
    }

    static func missingZoneKind(for error: Error) -> MissingZoneKind {
        guard let ckError = error as? CKError else { return .none }
        switch ckError.code {
        case .zoneNotFound:
            return .missing
        case .userDeletedZone:
            return .userDeleted
        case .partialFailure:
            guard let partial = ckError.partialErrorsByItemID?.values, !partial.isEmpty else {
                return .none
            }
            var sawNonMissing = false
            for child in partial {
                guard let childError = child as? CKError else {
                    sawNonMissing = true
                    continue
                }
                switch childError.code {
                case .zoneNotFound: continue
                case .userDeletedZone: return .userDeleted
                default: sawNonMissing = true
                }
            }
            return sawNonMissing ? .none : .missing
        default:
            return .none
        }
    }

    static func isMissingZone(_ error: Error) -> Bool {
        missingZoneKind(for: error) == .missing
    }

    static func interruption(for error: Error) -> SyncInterruption {
        guard let ckError = error as? CKError else { return .unknown }
        switch ckError.code {
        case .notAuthenticated: return .notSignedIn
        case .networkUnavailable, .networkFailure: return .offline
        case .quotaExceeded: return .iCloudFull
        case .userDeletedZone: return .iCloudDataDeleted
        default: return .unknown
        }
    }

    /// A delete of a record iCloud no longer has is done: another device, or
    /// an earlier attempt, already removed it.
    static func deletionIsComplete(for code: CKError.Code) -> Bool {
        code == .unknownItem
    }

    static func failedDeleteIndicatesPurge(for code: CKError.Code) -> Bool {
        code == .userDeletedZone
    }

    static func failedSaveRecovery(for code: CKError.Code) -> FailedSaveRecovery {
        switch code {
        case .serverRecordChanged: return .resolveConflict
        case .zoneNotFound: return .recreateZone
        case .userDeletedZone: return .pauseForPurge
        case .quotaExceeded: return .pauseForQuota
        default: return .deferToEngine
        }
    }
}
