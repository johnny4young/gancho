import CloudKit

/// The engine's pending changes, without the engine, so tests can hold them.
protocol SyncUploadQueue: AnyObject, Sendable {
    var pendingDatabaseChanges: [CKSyncEngine.PendingDatabaseChange] { get }
    var pendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange] { get }
    func add(pendingDatabaseChanges: [CKSyncEngine.PendingDatabaseChange])
    func remove(pendingDatabaseChanges: [CKSyncEngine.PendingDatabaseChange])
    func add(pendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange])
    func remove(pendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange])
}

extension CKSyncEngine.State: SyncUploadQueue {}

extension SyncUploadQueue {
    /// Makes `zones` the only zones the engine will create.
    func setZoneSaves(_ zones: Set<String>) {
        var missing = zones
        remove(
            pendingDatabaseChanges: pendingDatabaseChanges.filter { change in
                guard case .saveZone(let zone) = change else { return true }
                return missing.remove(zone.zoneID.zoneName) == nil
            })
        add(
            pendingDatabaseChanges: missing.map {
                .saveZone(
                    CKRecordZone(zoneID: .init(zoneName: $0, ownerName: CKCurrentUserDefaultName)))
            })
    }
}
