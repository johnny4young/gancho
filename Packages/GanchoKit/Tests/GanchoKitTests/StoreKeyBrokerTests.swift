#if os(macOS)
    import Foundation
    import Testing

    @testable import GanchoKit

    private struct StaticPeerVerifier: StoreKeyPeerVerifier {
        let authorized: Bool
        func isAuthorized(clientDescriptor: Int32) -> Bool { authorized }
    }

    @Suite("StoreKeyBroker — verified local CLI key handoff")
    struct StoreKeyBrokerTests {
        private func makeShortTempDirectory() throws -> URL {
            let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
                .appendingPathComponent(
                    "gancho-brk-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }

        private func sampleKey(fill: UInt8) -> String {
            String(repeating: String(format: "%02x", fill), count: 32)
        }

        @Test("Authorized peer receives the active store key and auxiliary open succeeds")
        func authorizedPeerReceivesKeyAndOpensStore() async throws {
            let dir = try makeShortTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            let syncKey = sampleKey(fill: 0x4A)
            let ownerStore = try GRDBClipboardStore(directory: dir, passphrase: syncKey)
            _ = try await ownerStore.insert(
                ClipItem(kind: .text, preview: "from app", contentHash: "h1"),
                content: .text("from app"))

            let server = try StoreKeyBrokerServer(
                directory: dir,
                keyProvider: { syncKey },
                peerVerifier: StaticPeerVerifier(authorized: true))
            try server.start()
            defer { server.stop() }

            // Simulate an auxiliary CLI whose direct Keychain query returns -34018.
            let fakeKeychain = KeychainPassphraseStore(
                operations: UnavailableSynchronizableKeychain())
            let auxStore = try GRDBClipboardStore.encrypted(
                directory: dir,
                keychain: fakeKeychain,
                role: .auxiliary,
                rawKeyAdoption: false)
            #expect(try await auxStore.count() == 1)
        }

        @Test("Unauthorized peer is denied and auxiliary open fails closed without archiving")
        func unauthorizedPeerFailsClosed() throws {
            let dir = try makeShortTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            let syncKey = sampleKey(fill: 0x5B)
            _ = try GRDBClipboardStore(directory: dir, passphrase: syncKey)

            let server = try StoreKeyBrokerServer(
                directory: dir,
                keyProvider: { syncKey },
                peerVerifier: StaticPeerVerifier(authorized: false))
            try server.start()
            defer { server.stop() }

            #expect(StoreKeyBrokerClient.requestKey(in: dir) == nil)
            let fakeKeychain = KeychainPassphraseStore(
                operations: UnavailableSynchronizableKeychain())
            #expect(throws: KeychainPassphraseStore.Failure.keyUnreachable) {
                _ = try GRDBClipboardStore.encrypted(
                    directory: dir,
                    keychain: fakeKeychain,
                    role: .auxiliary,
                    rawKeyAdoption: false)
            }
            let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            #expect(!names.contains { $0.hasPrefix(".unreadable-") })
        }

        @Test("A denied Keychain prompt fails closed instead of asking the broker")
        func deniedKeychainPromptSkipsBroker() async throws {
            let dir = try makeShortTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let key = sampleKey(fill: 0x6C)
            _ = try GRDBClipboardStore(directory: dir, passphrase: key)
            for status in [errSecUserCanceled, errSecAuthFailed] {
                let keychain = KeychainPassphraseStore(
                    operations: FakePassphraseKeychain(localReadStatus: status))
                #expect(throws: (any Error).self) {
                    _ = try GRDBClipboardStore.encrypted(
                        directory: dir, keychain: keychain, role: .auxiliary,
                        rawKeyAdoption: false, brokerKeyProvider: { key })
                }
            }
        }

        @Test("Broker rejects malformed key material from keyProvider")
        func malformedKeyNeverServed() throws {
            let dir = try makeShortTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            let server = try StoreKeyBrokerServer(
                directory: dir,
                keyProvider: { "not-a-valid-32-byte-key" },
                peerVerifier: StaticPeerVerifier(authorized: true))
            try server.start()
            defer { server.stop() }

            #expect(StoreKeyBrokerClient.requestKey(in: dir) == nil)
        }

        @Test("Stopping broker unlinks socket and subsequent client requests return nil")
        func stopUnlinksSocket() throws {
            let dir = try makeShortTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            let key = sampleKey(fill: 0x6C)
            let server = try StoreKeyBrokerServer(
                directory: dir,
                keyProvider: { key },
                peerVerifier: StaticPeerVerifier(authorized: true))
            try server.start()
            #expect(StoreKeyBrokerClient.requestKey(in: dir) == key)

            server.stop()
            #expect(!FileManager.default.fileExists(atPath: server.socketURL.path))
            #expect(StoreKeyBrokerClient.requestKey(in: dir) == nil)
        }

        @Test("Requirement accepts only the CLI, and Release adds the Developer ID marker")
        func requirementStringMatchesCLIAndTeam() throws {
            for requiringDeveloperID in [false, true] {
                let req = SystemStoreKeyPeerVerifier.requirementString(
                    teamID: "JGWX5ZT2N2", requiringDeveloperID: requiringDeveloperID)
                var parsed: SecRequirement?
                #expect(
                    SecRequirementCreateWithString(req as CFString, [], &parsed) == errSecSuccess)
                #expect(req.contains("anchor apple generic"))
                #expect(req.contains("identifier \"com.johnny4young.gancho.cli\""))
                #expect(!req.contains("\"com.johnny4young.gancho\""))
                #expect(!req.contains("com.johnny4young.gancho.debug"))
                #expect(req.contains("certificate leaf[subject.OU] = \"JGWX5ZT2N2\""))
                #expect(
                    req.contains("certificate leaf[field.1.2.840.113635.100.6.1.13]")
                        == requiringDeveloperID)
            }
            #expect(SystemStoreKeyPeerVerifier.isValidTeamID("JGWX5ZT2N2"))
            #expect(!SystemStoreKeyPeerVerifier.isValidTeamID("BAD\"TEAM"))
        }

        @Test("Release peers need the hardened runtime and no get-task-allow")
        func releaseStatusRequiresHardenedRuntime() {
            let runtime: UInt32 = 0x0001_0000
            let getTaskAllow: UInt32 = 0x0000_0004
            #expect(SystemStoreKeyPeerVerifier.isHardenedReleaseStatus(runtime))
            #expect(!SystemStoreKeyPeerVerifier.isHardenedReleaseStatus(runtime | getTaskAllow))
            #expect(!SystemStoreKeyPeerVerifier.isHardenedReleaseStatus(0))
        }

        @Test("Unsigned build without Team ID fails closed and never authorizes peers")
        func unsignedVerifierFailsClosed() {
            let verifier = SystemStoreKeyPeerVerifier(hostTeamID: nil)
            #expect(!verifier.isAuthorized(clientDescriptor: -1))
            let invalidTeam = SystemStoreKeyPeerVerifier(hostTeamID: "bad-team")
            #expect(!invalidTeam.isAuthorized(clientDescriptor: -1))
        }
    }

    private final class UnavailableSynchronizableKeychain: PassphraseKeychainOperations,
        @unchecked Sendable
    {
        func read(_ query: [String: Any]) -> (OSStatus, Data?) {
            let isSync = (query[kSecAttrSynchronizable as String] as? Bool) == true
            return (isSync ? errSecMissingEntitlement : errSecItemNotFound, nil)
        }

        func add(_ query: [String: Any]) -> OSStatus {
            errSecMissingEntitlement
        }

        func delete(_ query: [String: Any]) -> OSStatus {
            errSecItemNotFound
        }
    }
#endif
