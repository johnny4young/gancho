import Foundation
import Testing

@testable import GanchoKit

@Suite("Settings portability")
struct SettingsSnapshotTests {
    @Test("Snapshot round-trips retention, prefs payload, and app extras")
    func roundTrip() throws {
        let retention = RetentionPolicy(
            global: .week, perKind: [.image: .day], sensitiveLifetime: 300)
        let snapshot = SettingsSnapshot(
            retention: retention,
            capturePreferencesJSON: Data(#"{"captureImages":false}"#.utf8),
            appSettings: ["panel-position": "atCursor", "show-in-dock": "true"])

        let decoded = try SettingsSnapshot.decode(try snapshot.encoded())
        #expect(decoded == snapshot)
        #expect(decoded.version == 1)
    }

    @Test("Snapshots never carry clip content fields")
    func contentFree() throws {
        let snapshot = SettingsSnapshot(
            retention: RetentionPolicy(), capturePreferencesJSON: Data())
        let object = try JSONSerialization.jsonObject(with: snapshot.encoded())
        let keys = (object as? [String: Any])?.keys.sorted() ?? []
        #expect(keys == ["appSettings", "capturePreferencesJSON", "retention", "version"])
    }

    private func exported(
        _ retention: RetentionPolicy, isDefault: Bool
    ) throws -> SettingsSnapshot {
        try SettingsSnapshot.decode(
            SettingsSnapshot(
                retention: retention, retentionIsDefault: isDefault, capturePreferencesJSON: Data()
            ).encoded())
    }

    @Test("Importing an untouched default keeps this device's window but takes other edits")
    func importedDefaultNeverShrinksHistory() throws {
        let suite = "com.johnny4young.gancho.tests.snapshot.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let snapshot = try exported(
            RetentionPolicy(global: .month, perKind: [.image: .week], sensitiveLifetime: 300),
            isDefault: true)

        // A new device still promotes when sync turns on later.
        RetentionPolicy.bootstrapIfNeeded(in: defaults, storeDirectory: nil)
        #expect(snapshot.applyRetention(to: defaults).global == .month)
        let promoted = try #require(
            RetentionPolicy.promoteAutoAssignedDefaultIfNeeded(in: defaults))
        #expect(promoted.global == .year)

        // Sync already promoted this device: the file must not bring 30 days back.
        let imported = snapshot.applyRetention(to: defaults)
        #expect(
            imported
                == RetentionPolicy(
                    global: .year, perKind: [.image: .week], sensitiveLifetime: 300))
        #expect(RetentionPolicy.load(from: defaults) == imported)
        #expect(!RetentionPolicy.isAutoAssignedDefault(in: defaults))
    }

    @Test("An untouched default exports 1 year, for versions that ignore the flag")
    func defaultExportsOneYear() throws {
        let snapshot = try exported(
            RetentionPolicy(global: .month, perKind: [.image: .week], sensitiveLifetime: 300),
            isDefault: true)
        #expect(
            snapshot.retention
                == RetentionPolicy(
                    global: .year, perKind: [.image: .week], sensitiveLifetime: 300))
        #expect(snapshot.retentionIsDefault == true)
        #expect(
            try exported(RetentionPolicy(global: .month), isDefault: false).retention.global
                == .month)
    }

    @Test("Importing a chosen window applies it, also from files without the default flag")
    func importedChoiceApplies() throws {
        let suite = "com.johnny4young.gancho.tests.snapshot.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        RetentionPolicy.bootstrapIfNeeded(in: defaults, storeDirectory: nil)

        let snapshot = try exported(RetentionPolicy(global: .month), isDefault: false)
        #expect(snapshot.retentionIsDefault == nil)
        #expect(snapshot.applyRetention(to: defaults).global == .month)
        #expect(!RetentionPolicy.isAutoAssignedDefault(in: defaults))
        #expect(RetentionPolicy.promoteAutoAssignedDefaultIfNeeded(in: defaults) == nil)
    }

    @Test("An unsupported settings version cannot be imported", arguments: [-1, 0, 2, Int.max])
    func rejectsUnsupportedVersions(_ version: Int) throws {
        let snapshot = SettingsSnapshot(
            version: version,
            retention: RetentionPolicy(global: .day),
            capturePreferencesJSON: Data(#"{"captureImages":false}"#.utf8),
            appSettings: ["panel-position": "atCursor"])
        let data = try snapshot.encoded()

        #expect(throws: (any Error).self) {
            try SettingsSnapshot.decode(data)
        }
    }
}
