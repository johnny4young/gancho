import Foundation
import Security
import Testing

@testable import GanchoKit

private final class EmptyKeychain: PassphraseKeychainOperations, @unchecked Sendable {
    private(set) var adds = 0
    func read(_ query: [String: Any]) -> (OSStatus, Data?) { (errSecItemNotFound, nil) }
    func add(_ query: [String: Any]) -> OSStatus {
        adds += 1
        return errSecSuccess
    }
    func delete(_ query: [String: Any]) -> OSStatus { errSecSuccess }
}

@Suite("Inbox landing — keys and entry points")
struct InboxLandingGuardTests {
    @Test("Without a key, landing makes neither a key nor a store")
    func createsNothing() throws {
        let keychain = EmptyKeychain()
        let passphrases = KeychainPassphraseStore(operations: keychain)
        #expect(try StoreContentKey.loadExisting(from: passphrases) == nil)
        #expect(
            SecretExceptionKeyStore(accessGroup: nil, operations: keychain).existingKey() == nil)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "landing-no-key-\(UUID())")
        #expect(throws: KeychainPassphraseStore.Failure.self) {
            try GRDBClipboardStore.encrypted(
                directory: directory, keychain: passphrases, role: .auxiliary,
                brokerKeyProvider: { nil })
        }
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(keychain.adds == 0)
    }

    @Test("An existing key opens what the share extension sealed")
    func sameKeyAsDeposits() throws {
        let passphrase = try KeychainPassphraseStore.generateKey()
        let passphrases = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: passphrase, sync: nil))
        #expect(
            try StoreContentKey.loadExisting(from: passphrases)
                == BlobStore.encryptionKeyData(for: passphrases.loadOrCreateKey()))
    }

    /// A reader that opens the store directly misses what waits in the inbox.
    /// Saving and acting on a clip already chosen do not need it.
    @Test("Everything that reads history outside the app lands shared items first")
    func readersLandFirst() throws {
        var plainOpens: [String: Int] = [:]
        var landings: Set<String> = []
        for folder in ["GanchoiOS", "GanchoShared", "GanchoWidgets", "GanchoKeyboard"] {
            let root = LocalizationTests.repoRoot.appendingPathComponent("Apps/\(folder)")
            let files = try #require(
                FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            for case let url as URL in files where url.pathExtension == "swift" {
                let source = try String(contentsOf: url, encoding: .utf8)
                let opens = source.components(separatedBy: "IntentStore.open()").count - 1
                if opens > 0 { plainOpens[url.lastPathComponent] = opens }
                if source.contains(
                    /IntentStore\.(openWithSharedItems|landSharedItems|discardSensitiveSharedItems)\(/
                ) {
                    landings.insert(url.lastPathComponent)
                }
            }
        }
        #expect(
            plainOpens == [
                "CaptureIntents.swift": 2, "KeyboardModel.swift": 1, "PinClipIntent.swift": 1,
                "SharedCapture.swift": 1, "WidgetState.swift": 1
            ])
        #expect(
            landings == [
                "CaptureIntents.swift", "KeyboardModel.swift", "RecentClipsWidget.swift"
            ])
    }

    @Test("The keyboard shows its list first and lands off the main actor, one at a time")
    func keyboardNeverWaits() throws {
        func source(_ path: String) throws -> String {
            try String(
                contentsOf: LocalizationTests.repoRoot.appendingPathComponent(path), encoding: .utf8
            )
        }
        let landing = try #require(
            source("Apps/GanchoKeyboard/KeyboardModel.swift")
                .components(separatedBy: "private func landSharedItems()").last)
        let list = try #require(landing.range(of: "await reloadTask?.value"))
        let drain = try #require(landing.range(of: "await IntentStore.landSharedItems("))
        #expect(list.upperBound < drain.lowerBound)
        #expect(landing.contains("landing.landed + landing.alreadyStored > 0 { scheduleReload() }"))
        let store = try source("Apps/GanchoShared/SharedCaptureIntent.swift")
        #expect(store.contains(/@concurrent\s+@discardableResult\s+nonisolated static func land/))
        #expect(store.contains("landings = EnrichmentScheduler(limit: 1)"))
        #expect(store.contains(/static func land[\s\S]{0,200}await landings\.run/))
        #expect(
            try source("Apps/GanchoKeyboard/KeyboardViewController.swift")
                .contains("model?.stopLanding()"))
    }

    @Test("The app counts and announces a shared item only the first time")
    func announcesOnce() throws {
        let source = try String(
            contentsOf: LocalizationTests.repoRoot.appendingPathComponent(
                "Apps/GanchoiOS/IOSAppModel.swift"), encoding: .utf8)
        let finish = try #require(
            source.components(separatedBy: "private func finishInbox(").last?
                .components(separatedBy: "\n    }\n").first)
        #expect(finish.contains(/claim\(delivery\.id\)\s+if isNews \{\s+await presentIngestion\(/))
        #expect(finish.contains("if isNews { noteInboxDrain("))
    }
}
