import CloudKit
import GanchoKit
import Testing

@testable import GanchoSync

@Suite("CloudKit sync policy")
struct CloudKitSyncPolicyTests {
    @Test(
        "User-facing interruptions stay structured",
        arguments: [
            (CKError.Code.notAuthenticated, SyncInterruption.notSignedIn),
            (.networkUnavailable, .offline),
            (.networkFailure, .offline),
            (.quotaExceeded, .iCloudFull),
            (.userDeletedZone, .iCloudDataDeleted),
            (.serverRejectedRequest, .unknown)
        ])
    func interruptions(code: CKError.Code, expected: SyncInterruption) {
        #expect(CloudKitSyncPolicy.interruption(for: error(code)) == expected)
    }

    @Test("Non-CloudKit failures do not leak implementation detail")
    func unknownInterruption() {
        #expect(CloudKitSyncPolicy.interruption(for: TestFailure()) == .unknown)
    }

    @Test("Only a missing record counts as a finished delete")
    func finishedDeletes() {
        #expect(CloudKitSyncPolicy.deletionIsComplete(for: .unknownItem))
        #expect(!CloudKitSyncPolicy.deletionIsComplete(for: .networkFailure))
        #expect(!CloudKitSyncPolicy.deletionIsComplete(for: .serverRecordChanged))
    }

    @Test(
        "Failed saves choose one explicit recovery",
        arguments: [
            (
                CKError.Code.serverRecordChanged,
                CloudKitSyncPolicy.FailedSaveRecovery.resolveConflict
            ),
            (.zoneNotFound, .recreateZone),
            (.userDeletedZone, .pauseForPurge),
            (.quotaExceeded, .pauseForQuota),
            (.networkFailure, .deferToEngine),
            (.requestRateLimited, .deferToEngine)
        ])
    func failedSaveRecovery(
        code: CKError.Code,
        expected: CloudKitSyncPolicy.FailedSaveRecovery
    ) {
        #expect(CloudKitSyncPolicy.failedSaveRecovery(for: code) == expected)
    }

    @Test("An empty partial failure is not mistaken for a missing zone")
    func emptyPartialFailure() {
        let partial = error(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: [:]])
        #expect(!CloudKitSyncPolicy.isMissingZone(partial))
        #expect(CloudKitSyncPolicy.missingZoneKind(for: partial) == .none)
    }

    @Test("A non-CloudKit partial child prevents missing-zone classification")
    func foreignPartialFailure() {
        let partial = error(
            .partialFailure,
            userInfo: [
                CKPartialErrorsByItemIDKey: [
                    "zone": error(.zoneNotFound),
                    "foreign": TestFailure()
                ]
            ])
        #expect(!CloudKitSyncPolicy.isMissingZone(partial))
        #expect(CloudKitSyncPolicy.missingZoneKind(for: partial) == .none)
    }

    @Test("Deletion reason mapping handles known CloudKit cases")
    func zoneDeletionReasons() {
        #expect(CloudKitSyncPolicy.zoneDeletionReason(from: .deleted) == .deleted)
        #expect(CloudKitSyncPolicy.zoneDeletionReason(from: .purged) == .purged)
        #expect(
            CloudKitSyncPolicy.zoneDeletionReason(from: .encryptedDataReset) == .encryptedDataReset)
    }

    @Test("Duplicate zone deletions fail closed toward pauseForPurge without trapping")
    func mergeZoneDeletionsPrefersPurge() {
        let deletedFirst = CloudKitSyncPolicy.mergeZoneDeletions([
            ("clips", .deleted),
            ("clips", .purged)
        ])
        #expect(deletedFirst["clips"] == .purged)

        let purgedFirst = CloudKitSyncPolicy.mergeZoneDeletions([
            ("clips", .purged),
            ("clips", .deleted)
        ])
        #expect(purgedFirst["clips"] == .purged)

        let resetOnly = CloudKitSyncPolicy.mergeZoneDeletions([
            ("clips", .deleted),
            ("clips", .encryptedDataReset)
        ])
        #expect(resetOnly["clips"] == .encryptedDataReset)
    }

    @Test("Deletion reason policy fails closed for purged and unknown reasons")
    func zoneDeletionActions() {
        #expect(CloudKitSyncPolicy.zoneDeletionAction(for: .deleted) == .resetAndRecreate)
        #expect(
            CloudKitSyncPolicy.zoneDeletionAction(for: .encryptedDataReset) == .resetAndRecreate)
        #expect(CloudKitSyncPolicy.zoneDeletionAction(for: .purged) == .pauseForPurge)
        #expect(CloudKitSyncPolicy.zoneDeletionAction(for: .unknown) == .pauseForPurge)
    }

    @Test("Missing-zone classification distinguishes zoneNotFound from userDeletedZone")
    func missingZoneKinds() {
        #expect(CloudKitSyncPolicy.missingZoneKind(for: error(.zoneNotFound)) == .missing)
        #expect(CloudKitSyncPolicy.isMissingZone(error(.zoneNotFound)))
        #expect(CloudKitSyncPolicy.missingZoneKind(for: error(.userDeletedZone)) == .userDeleted)
        #expect(!CloudKitSyncPolicy.isMissingZone(error(.userDeletedZone)))

        let allMissing = error(
            .partialFailure,
            userInfo: [CKPartialErrorsByItemIDKey: ["a": error(.zoneNotFound)]])
        #expect(CloudKitSyncPolicy.missingZoneKind(for: allMissing) == .missing)

        let mixedPurge = error(
            .partialFailure,
            userInfo: [
                CKPartialErrorsByItemIDKey: [
                    "a": error(.zoneNotFound), "b": error(.userDeletedZone)
                ]
            ])
        #expect(CloudKitSyncPolicy.missingZoneKind(for: mixedPurge) == .userDeleted)
        #expect(!CloudKitSyncPolicy.isMissingZone(mixedPurge))

        let purgeWithNetwork = error(
            .partialFailure,
            userInfo: [
                CKPartialErrorsByItemIDKey: [
                    "a": error(.userDeletedZone), "b": error(.networkFailure)
                ]
            ])
        #expect(CloudKitSyncPolicy.missingZoneKind(for: purgeWithNetwork) == .userDeleted)
        #expect(!CloudKitSyncPolicy.isMissingZone(purgeWithNetwork))

        let purgeWithForeign = error(
            .partialFailure,
            userInfo: [
                CKPartialErrorsByItemIDKey: [
                    "a": error(.userDeletedZone), "b": TestFailure()
                ]
            ])
        #expect(CloudKitSyncPolicy.missingZoneKind(for: purgeWithForeign) == .userDeleted)
        #expect(!CloudKitSyncPolicy.isMissingZone(purgeWithForeign))
    }

    @Test("Only userDeletedZone marks a failed delete as a purge")
    func failedDeletePurgeClassification() {
        #expect(CloudKitSyncPolicy.failedDeleteIndicatesPurge(for: .userDeletedZone))
        #expect(!CloudKitSyncPolicy.failedDeleteIndicatesPurge(for: .unknownItem))
        #expect(!CloudKitSyncPolicy.failedDeleteIndicatesPurge(for: .networkFailure))
    }

    private func error(_ code: CKError.Code, userInfo: [String: Any] = [:]) -> Error {
        NSError(domain: CKError.errorDomain, code: code.rawValue, userInfo: userInfo)
    }

    private struct TestFailure: Error {}
}
