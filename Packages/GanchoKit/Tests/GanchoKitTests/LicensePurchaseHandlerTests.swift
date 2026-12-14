import Foundation
import Testing

@testable import GanchoKit

@MainActor
@Suite("Direct-download license purchase handler")
struct LicensePurchaseHandlerTests {
    private func service(activated: Bool) -> LicenseActivationService {
        // The happy path carries the pinned Gancho store/product identity,
        // mirroring what the live License API always sends. Derived from the
        // pinned constants so retuning them can't rot this fixture; the
        // literal identity is asserted once, in
        // `LicenseActivationTests.pinnedIdentityIsTheLiveProduct`.
        let json =
            activated
            ? #"{"activated":true,"valid":true,"instance":{"id":"inst-99"},"#
                + #""meta":{"store_id":\#(LemonSqueezyValidator.expectedStoreID),"#
                + #""product_id":\#(LemonSqueezyValidator.expectedProductID)}}"#
            : #"{"activated":false,"error":"license_key not found."}"#
        let transport: LemonSqueezyValidator.Transport = { request in
            (
                Data(json.utf8),
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
        return LicenseActivationService(
            validator: LemonSqueezyValidator(transport: transport))
    }

    private func handler(
        store: any LicenseTokenStore, activated: Bool
    )
        -> LicenseKeyPurchaseHandler
    {
        LicenseKeyPurchaseHandler(
            store: store, activation: service(activated: activated),
            instanceName: "Test Mac")
    }

    @Test("No stored activation record means Free")
    func emptyIsFree() async {
        let handler = handler(store: InMemoryLicenseTokenStore(), activated: true)
        #expect(await handler.currentTier() == .free)
    }

    @Test("Activating a valid key stores a record and unlocks Pro")
    func activateUnlocksPro() async {
        let store = InMemoryLicenseTokenStore()
        let handler = handler(store: store, activated: true)
        #expect(await handler.activate(licenseKey: "GOOD-KEY") == true)
        #expect(await handler.currentTier() == .pro)
        #expect(store.load() != nil)
    }

    @Test("A key Lemon Squeezy rejects leaves the user Free")
    func rejectedStaysFree() async {
        let store = InMemoryLicenseTokenStore()
        let handler = handler(store: store, activated: false)
        #expect(await handler.activate(licenseKey: "BAD-KEY") == false)
        #expect(await handler.currentTier() == .free)
        #expect(store.load() == nil)
    }

    @Test("An empty key never calls out and stays Free")
    func emptyKeyRejected() async {
        let handler = handler(store: InMemoryLicenseTokenStore(), activated: true)
        #expect(await handler.activate(licenseKey: "   ") == false)
    }

    /// Whatever ends up in the Keychain slot, only a record Gancho can actually
    /// decode may unlock Pro — a stray value, a truncated write, or a leftover
    /// from an older format must read as Free rather than as an entitlement.
    @Test("Unreadable stored content is not an entitlement")
    func unreadableRecordRejected() async {
        for junk in ["", "not-json", #"{"licenseKey":"K"}"#, "eyJhIjoxfQ=="] {
            let handler = handler(
                store: InMemoryLicenseTokenStore(token: junk), activated: true)
            #expect(await handler.currentTier() == .free)
        }
    }

    // MARK: - Distinguishable activation results (drives the paywall's guidance)

    @Test("activateResult reports .activated for a good key")
    func resultActivated() async {
        let handler = handler(store: InMemoryLicenseTokenStore(), activated: true)
        #expect(await handler.activateResult(licenseKey: "GOOD-KEY") == .activated)
    }

    @Test("A key Lemon Squeezy rejects reports .invalidKey, not a network error")
    func resultInvalidKey() async {
        let handler = handler(store: InMemoryLicenseTokenStore(), activated: false)
        guard case .invalidKey = await handler.activateResult(licenseKey: "BAD-KEY") else {
            Issue.record("expected .invalidKey")
            return
        }
    }

    @Test("An empty key reports .invalidKey without ever calling out")
    func resultEmptyKey() async {
        let handler = handler(store: InMemoryLicenseTokenStore(), activated: true)
        guard case .invalidKey = await handler.activateResult(licenseKey: "   ") else {
            Issue.record("expected .invalidKey for an empty key")
            return
        }
    }

    @Test("A server that can't be reached reports .networkUnavailable")
    func resultNetworkUnavailable() async {
        let transport: LemonSqueezyValidator.Transport = { _ in
            throw URLError(.notConnectedToInternet)
        }
        let handler = LicenseKeyPurchaseHandler(
            store: InMemoryLicenseTokenStore(),
            activation: LicenseActivationService(
                validator: LemonSqueezyValidator(transport: transport)),
            instanceName: "Test Mac")
        guard case .networkUnavailable = await handler.activateResult(licenseKey: "GOOD-KEY")
        else {
            Issue.record("expected .networkUnavailable")
            return
        }
    }

    @Test("A handler that can't license keys reports .notLicensable")
    func defaultReportsNotLicensable() async {
        #expect(
            await UnavailablePurchaseHandler().activateResult(licenseKey: "X") == .notLicensable)
        #expect(await UnavailablePurchaseHandler().activate(licenseKey: "X") == false)
    }

    @Test("A valid key whose record can't persist reports storage failure")
    func resultStorageUnavailable() async {
        let handler = LicenseKeyPurchaseHandler(
            store: FailingLicenseTokenStore(),
            activation: service(activated: true), instanceName: "Test Mac")
        guard case .storageUnavailable = await handler.activateResult(licenseKey: "GOOD-KEY")
        else {
            Issue.record("expected .storageUnavailable when the store can't save")
            return
        }
        // The entitlement must not have "taken" — currentTier still reads Free.
        #expect(await handler.currentTier() == .free)
    }

    /// A revocation that cannot be written to the Keychain must still revoke.
    /// Otherwise a failing clear would silently keep Pro alive on a refunded
    /// license — the exact outcome the "Lemon Squeezy is the authority" design
    /// exists to prevent.
    /// Encodes a record exactly as the handler persists it, so a test can seed
    /// a store with an activation that is already in place.
    private func storedJSON(_ record: LicenseActivationRecord) throws -> String {
        let data = try JSONEncoder.license.encode(record)
        return String(bytes: data, encoding: .utf8) ?? ""
    }

    @Test("A revoked license drops to Free even when the record can't be cleared")
    func revocationSticksWhenClearFails() async throws {
        let stored = LicenseActivationRecord(
            licenseKey: "K", instanceID: "i-1",
            activatedAt: Date(timeIntervalSince1970: 0),
            lastValidatedAt: Date(timeIntervalSince1970: 0))
        let store = UnclearableLicenseTokenStore(token: try storedJSON(stored))
        let transport: LemonSqueezyValidator.Transport = { request in
            (
                Data(#"{"valid":false,"error":"license_key is disabled."}"#.utf8),
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
        // Far past the revalidation interval, so the refresh actually runs.
        let later = Date(
            timeIntervalSince1970: LicenseEntitlementPolicy.revalidationInterval + 1)
        let handler = LicenseKeyPurchaseHandler(
            store: store,
            activation: LicenseActivationService(
                validator: LemonSqueezyValidator(transport: transport), now: { later }),
            instanceName: "Test Mac", now: { later })

        #expect(await handler.currentTier() == .pro)
        #expect(await handler.refreshIfNeeded() == .free)
        // The store still holds the stale record; the entitlement must not.
        #expect(store.load() != nil)
        #expect(await handler.currentTier() == .free)
    }

    @Test("Rate limits and server errors preserve the stored license and grace")
    func httpOutagePreservesStoredLicense() async throws {
        let stored = LicenseActivationRecord(
            licenseKey: "K", instanceID: "i-1",
            activatedAt: Date(timeIntervalSince1970: 0),
            lastValidatedAt: Date(timeIntervalSince1970: 0))
        let encoded = try storedJSON(stored)
        let later = Date(
            timeIntervalSince1970: LicenseEntitlementPolicy.revalidationInterval + 1)

        for status in [429, 500, 503] {
            let store = InMemoryLicenseTokenStore(token: encoded)
            let transport: LemonSqueezyValidator.Transport = { request in
                (
                    Data(#"{"valid":false,"error":"license_key is disabled."}"#.utf8),
                    HTTPURLResponse(
                        url: request.url!, statusCode: status,
                        httpVersion: nil, headerFields: nil)!
                )
            }
            let handler = LicenseKeyPurchaseHandler(
                store: store,
                activation: LicenseActivationService(
                    validator: LemonSqueezyValidator(transport: transport), now: { later }),
                instanceName: "Test Mac", now: { later })

            #expect(await handler.refreshIfNeeded() == .pro)
            #expect(store.load() == encoded)
            #expect(await handler.currentTier() == .pro)
        }
    }

    /// Lemon Squeezy reports a refunded or disabled key as a 4xx denial. That
    /// is the authority saying no, so it must revoke and clear the record —
    /// not read as an outage that preserves grace forever.
    @Test("A refunded license delivered as a 4xx denial revokes and clears")
    func fourXXDenialRevokesStoredLicense() async throws {
        let stored = LicenseActivationRecord(
            licenseKey: "K", instanceID: "i-1",
            activatedAt: Date(timeIntervalSince1970: 0),
            lastValidatedAt: Date(timeIntervalSince1970: 0))
        let store = InMemoryLicenseTokenStore(token: try storedJSON(stored))
        let later = Date(
            timeIntervalSince1970: LicenseEntitlementPolicy.revalidationInterval + 1)
        let transport: LemonSqueezyValidator.Transport = { request in
            (
                Data(#"{"valid":false,"error":"license_key is disabled."}"#.utf8),
                HTTPURLResponse(
                    url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
            )
        }
        let handler = LicenseKeyPurchaseHandler(
            store: store,
            activation: LicenseActivationService(
                validator: LemonSqueezyValidator(transport: transport), now: { later }),
            instanceName: "Test Mac", now: { later })

        #expect(await handler.refreshIfNeeded() == .free)
        #expect(store.load() == nil)
        #expect(await handler.currentTier() == .free)
    }

    /// The paywall's "Check again" must work the moment a lapsed user
    /// reconnects. If it merely deferred to the schedule it would strand them
    /// until the next interval — so this asserts the schedule is BYPASSED:
    /// the record was just validated, `needsRevalidation` is false, and a
    /// recheck still reaches Lemon Squeezy and applies the answer.
    @Test("Check again revalidates immediately, even when not due")
    func recheckIgnoresTheSchedule() async throws {
        let stamp = Date(timeIntervalSince1970: 1_000)
        let stored = LicenseActivationRecord(
            licenseKey: "K", instanceID: "i-1",
            activatedAt: stamp, lastValidatedAt: stamp)
        #expect(!LicenseEntitlementPolicy.needsRevalidation(stored, now: stamp))

        final class Box: @unchecked Sendable { var calls = 0 }
        let box = Box()
        let transport: LemonSqueezyValidator.Transport = { request in
            box.calls += 1
            return (
                Data(#"{"valid":false,"error":"license_key is disabled."}"#.utf8),
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
        let store = InMemoryLicenseTokenStore(token: try storedJSON(stored))
        let handler = LicenseKeyPurchaseHandler(
            store: store,
            activation: LicenseActivationService(
                validator: LemonSqueezyValidator(transport: transport), now: { stamp }),
            instanceName: "Test Mac", now: { stamp })

        // The scheduled path declines to call out; the on-demand path must not.
        #expect(await handler.refreshIfNeeded() == .pro)
        #expect(box.calls == 0)
        #expect(await handler.recheckNow() == .free)
        #expect(box.calls == 1)
    }

    /// Signing out releases the Lemon Squeezy slot. Even when that call cannot
    /// reach Lemon Squeezy, the local entitlement goes away: the user asked to
    /// sign out here, and the slot is reclaimable from their account.
    @Test("Deactivation drops Pro locally even when Lemon Squeezy is unreachable")
    func deactivateClearsLocallyWhenOffline() async throws {
        let stored = LicenseActivationRecord(
            licenseKey: "K", instanceID: "i-1",
            activatedAt: Date(timeIntervalSince1970: 0),
            lastValidatedAt: Date(timeIntervalSince1970: 0))
        let store = InMemoryLicenseTokenStore(token: try storedJSON(stored))
        // Just after the stamp: comfortably inside grace, so the record starts
        // out entitled and the test measures deactivation, not expiry.
        let soon = Date(timeIntervalSince1970: 60)
        let handler = LicenseKeyPurchaseHandler(
            store: store,
            activation: LicenseActivationService(
                validator: LemonSqueezyValidator(transport: { _ in
                    throw URLError(.notConnectedToInternet)
                }),
                now: { soon }),
            instanceName: "Test Mac", now: { soon })

        #expect(await handler.currentTier() == .pro)
        guard case .networkUnavailable = await handler.deactivate() else {
            Issue.record("expected the outage to be reported")
            return
        }
        #expect(store.load() == nil)
        #expect(await handler.currentTier() == .free)
    }

    /// A slot that was already released elsewhere (a support reset, a wiped
    /// Mac) answers deactivate with a 404 denial. That is Lemon Squeezy
    /// confirming there is nothing left to release, so the user must see a
    /// clean sign-out — not a network error implying the slot is still held.
    @Test("Deactivating an already-released slot reads as a clean release")
    func deactivateAlreadyReleasedSlotIsClean() async throws {
        let stored = LicenseActivationRecord(
            licenseKey: "K", instanceID: "i-1",
            activatedAt: Date(timeIntervalSince1970: 0),
            lastValidatedAt: Date(timeIntervalSince1970: 0))
        let store = InMemoryLicenseTokenStore(token: try storedJSON(stored))
        // Comfortably inside grace, so the record starts out entitled.
        let soon = Date(timeIntervalSince1970: 60)
        let transport: LemonSqueezyValidator.Transport = { request in
            (
                Data(#"{"deactivated":false,"error":"instance not found."}"#.utf8),
                HTTPURLResponse(
                    url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            )
        }
        let handler = LicenseKeyPurchaseHandler(
            store: store,
            activation: LicenseActivationService(
                validator: LemonSqueezyValidator(transport: transport), now: { soon }),
            instanceName: "Test Mac", now: { soon })

        #expect(await handler.currentTier() == .pro)
        #expect(await handler.deactivate() == .activated)
        #expect(store.load() == nil)
        #expect(await handler.currentTier() == .free)
    }
}

@MainActor
@Suite("Anonymous Pro instance label")
struct AnonymousInstanceNameTests {
    @Test("Activation sends a stable anonymous instance label and revalidation preserves it")
    func activationSendsStableAnonymousInstanceName() async throws {
        let recordedBodies = Box<String>([])
        let transport: LemonSqueezyValidator.Transport = { request in
            let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            recordedBodies.append(body)
            let path = request.url?.path ?? ""
            let json: String
            if path.hasSuffix("/validate") {
                json = """
                    {"valid":true,"instance":{"id":"inst-anon"},\
                    "meta":{"store_id":408765,"product_id":1178223}}
                    """
            } else if path.hasSuffix("/deactivate") {
                json = #"{"deactivated":true}"#
            } else {
                json = """
                    {"activated":true,"instance":{"id":"inst-anon"},\
                    "license_key":{"test_mode":false},\
                    "meta":{"store_id":408765,"product_id":1178223}}
                    """
            }
            return (
                Data(json.utf8),
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
        let store = InMemoryLicenseTokenStore()
        let handler = LicenseKeyPurchaseHandler(
            store: store,
            activation: LicenseActivationService(
                validator: LemonSqueezyValidator(transport: transport)))

        #expect(await handler.activateResult(licenseKey: "KEY-1") == .activated)
        let firstLabel = try #require(handler.activatedInstanceName)
        #expect(LicenseInstanceName.isAnonymousLabel(firstLabel))

        // Revalidation keeps the stored anonymous label intact.
        #expect(await handler.recheckNow() == .pro)
        #expect(handler.activatedInstanceName == firstLabel)

        // Re-activating while active reuses the same stored anonymous suffix.
        #expect(await handler.activateResult(licenseKey: "KEY-2") == .activated)
        #expect(handler.activatedInstanceName == firstLabel)

        let activationBodies = recordedBodies.values.filter { $0.contains("instance_name=") }
        #expect(activationBodies.count == 2)
        for body in activationBodies {
            let sent = URLComponents(string: "?\(body)")?
                .queryItems?
                .first(where: { $0.name == "instance_name" })?
                .value?
                .replacingOccurrences(of: "+", with: " ")
            #expect(sent == firstLabel)
        }

        // Deactivation clears the label and prevents cross-license correlation in the same session.
        #expect(await handler.deactivate() == .activated)
        #expect(handler.activatedInstanceName == nil)
    }

    @Test("Legacy activation records without instanceName still decode as Pro")
    func legacyRecordWithoutInstanceNameStillGrantsPro() async throws {
        let legacyJSON = """
            {"activatedAt":"2026-10-01T00:00:00Z","instanceID":"i-legacy",\
            "lastValidatedAt":"2026-10-01T00:00:00Z","licenseKey":"OLD-KEY"}
            """
        let store = InMemoryLicenseTokenStore(token: legacyJSON)
        let now = Date(timeIntervalSince1970: 1_790_812_860)  // 2026-10-01 + 60s
        let handler = LicenseKeyPurchaseHandler(
            store: store,
            activation: LicenseActivationService(
                validator: LemonSqueezyValidator(transport: { _ in
                    throw URLError(.notConnectedToInternet)
                }),
                now: { now }),
            now: { now })
        #expect(await handler.currentTier() == .pro)
        #expect(handler.activatedInstanceName == nil)
    }

    @Test("Production app and package code never reads host name outside local provenance")
    func licensingNeverReadsHostName() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let pattern = try Regex(
            #"Host\.current|ProcessInfo\.processInfo\.hostName|SCDynamicStoreCopyComputerName|gethostname"#
        )
        let roots = [
            repoRoot.appendingPathComponent("Apps", isDirectory: true),
            repoRoot.appendingPathComponent("Packages/GanchoKit/Sources", isDirectory: true)
        ]
        var offenders: [String] = []
        for root in roots {
            let enumerator = try #require(FileManager.default.enumerator(atPath: root.path))
            while let rel = enumerator.nextObject() as? String {
                guard rel.hasSuffix(".swift"), !rel.hasSuffix("PlatformDeviceProvenance.swift")
                else { continue }
                let text = try String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)
                for (index, line) in text.split(
                    separator: "\n", omittingEmptySubsequences: false
                ).enumerated() {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    guard !trimmed.hasPrefix("//") else { continue }
                    if line.contains(pattern) {
                        offenders.append("\(rel):\(index + 1)")
                    }
                }
            }
        }
        #expect(offenders.isEmpty, "do not read machine host name: \(offenders)")
    }
}

private final class Box<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Element] = []
    init(_ initial: [Element]) { storage = initial }
    func append(_ element: Element) { lock.withLock { storage.append(element) } }
    var values: [Element] { lock.withLock { storage } }
}

@MainActor
@Suite("License authority migration safety")
struct LicenseAuthorityMigrationTests {
    private func storedJSON(_ record: LicenseActivationRecord) throws -> String {
        try #require(String(data: try JSONEncoder.license.encode(record), encoding: .utf8))
    }

    @Test("Legacy-provider record never validates against new authority, revokes, or lapses grace")
    func legacyProviderRecordSurvivesNewAuthorityAnd404() async throws {
        // Pre-field JSON written before `provider` existed decodes as `.lemonSqueezy`.
        let preFieldJSON = """
            {"activatedAt":"2026-10-01T00:00:00Z","instanceID":"i-legacy",\
            "lastValidatedAt":"2026-10-01T00:00:00Z","licenseKey":"OLD-KEY"}
            """
        let store = InMemoryLicenseTokenStore(token: preFieldJSON)
        // Well past the 30-day offline grace window.
        let monthsLater = Date(timeIntervalSince1970: 1_800_000_000)
        let authority = StubLicenseAuthority(
            provider: .polar,
            validateResult: .rejected(reason: "404 Not Found"))
        let handler = LicenseKeyPurchaseHandler(
            store: store, authority: authority, instanceName: "Test Mac", now: { monthsLater })

        #expect(handler.needsMigration)
        #expect(handler.entitlement == .pro)
        #expect(await handler.refreshIfNeeded() == .pro)
        #expect(await handler.recheckNow() == .pro)
        #expect(authority.validateCalls == 0, "old keys must never be checked against a new vendor")
        #expect(store.load() == preFieldJSON, "legacy record stays intact until migrated")

        // A failed migration attempt keeps the legacy Pro record untouched.
        let rejected = await handler.activateResult(licenseKey: "BAD-NEW-KEY")
        #expect(rejected == .invalidKey(reason: "Rejected by stub"))
        #expect(await handler.currentTier() == .pro)
        #expect(handler.needsMigration)

        // Activating a valid new-provider key completes migration.
        let migrated = await handler.activateResult(licenseKey: "NEW-POLAR-KEY")
        #expect(migrated == .activated)
        #expect(!handler.needsMigration)
        #expect(await handler.currentTier() == .pro)
    }

    @Test("Pre-field Lemon Squeezy JSON still revalidates, revokes on JSON 404, and deactivates")
    func preFieldJSONDecodesAsLemonSqueezyAndRetainsLifecycle() async throws {
        let preFieldJSON = """
            {"activatedAt":"2026-10-01T00:00:00Z","instanceID":"i-ls-old",\
            "lastValidatedAt":"2026-10-01T00:00:00Z","licenseKey":"LS-OLD-KEY"}
            """
        let due = Date(timeIntervalSince1970: 1_800_000_000)
        let decoded = try JSONDecoder.license.decode(
            LicenseActivationRecord.self, from: Data(preFieldJSON.utf8))
        #expect(decoded.provider == .lemonSqueezy)

        // Against the active Lemon Squeezy authority, pre-field records do NOT
        // trigger migration, and a real JSON 404 denial still revokes.
        let revokeStore = InMemoryLicenseTokenStore(token: preFieldJSON)
        let json404Transport: LemonSqueezyValidator.Transport = { request in
            (
                Data(#"{"error":"license_key not found."}"#.utf8),
                HTTPURLResponse(
                    url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            )
        }
        let revokeHandler = LicenseKeyPurchaseHandler(
            store: revokeStore,
            authority: LemonSqueezyValidator(transport: json404Transport),
            instanceName: "Test Mac",
            now: { due })
        #expect(!revokeHandler.needsMigration)
        #expect(await revokeHandler.refreshIfNeeded() == .free)
        #expect(revokeStore.load() == nil)

        // Deactivating a pre-field record still calls /v1/licenses/deactivate.
        final class Counter: @unchecked Sendable { var deactivateCalls = 0 }
        let counter = Counter()
        let deactivateStore = InMemoryLicenseTokenStore(token: preFieldJSON)
        let deactivateHandler = LicenseKeyPurchaseHandler(
            store: deactivateStore,
            authority: LemonSqueezyValidator(transport: { request in
                if request.url?.path.hasSuffix("/deactivate") == true {
                    counter.deactivateCalls += 1
                }
                return (
                    Data(#"{"deactivated":true}"#.utf8),
                    HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }),
            instanceName: "Test Mac")
        #expect(await deactivateHandler.deactivate() == .activated)
        #expect(counter.deactivateCalls == 1)
    }

    @Test("Unknown future provider raw value decodes safely as legacy without dropping Pro")
    func unknownFutureProviderDecodesAsLegacy() throws {
        let futureJSON = """
            {"activatedAt":"2026-10-01T00:00:00Z","instanceID":"i-future",\
            "lastValidatedAt":"2026-10-01T00:00:00Z","licenseKey":"FUTURE-KEY",\
            "provider":"future-vendor"}
            """
        let record = try JSONDecoder.license.decode(
            LicenseActivationRecord.self, from: Data(futureJSON.utf8))
        #expect(record.provider == .legacy)
        #expect(
            LicenseEntitlementPolicy.entitlement(
                for: record, now: Date(timeIntervalSince1970: 1_900_000_000),
                activeProvider: .lemonSqueezy) == .pro)
    }

    @Test("Re-activating on the same provider releases the previous instance slot")
    func reactivatingSameProviderReleasesPreviousSlot() async throws {
        let prior = LicenseActivationRecord(
            licenseKey: "OLD-POLAR", instanceID: "polar-old",
            activatedAt: Date(timeIntervalSince1970: 1_000),
            lastValidatedAt: Date(timeIntervalSince1970: 1_000),
            provider: .polar)
        let store = InMemoryLicenseTokenStore(token: try storedJSON(prior))
        let authority = StubLicenseAuthority(
            provider: .polar, validateResult: .confirmed(instanceID: "polar-old"))
        let handler = LicenseKeyPurchaseHandler(
            store: store, authority: authority, instanceName: "Test Mac")

        #expect(await handler.activateResult(licenseKey: "NEW-POLAR-KEY") == .activated)
        await handler.priorSlotRelease?.value
        #expect(authority.deactivatedInstanceIDs == ["polar-old"])
    }

    @Test("Deactivating a mismatched-provider record drops local Pro and reports slot not released")
    func deactivateMismatchedProviderReportsUnreachable() async throws {
        let legacy = LicenseActivationRecord(
            licenseKey: "OLD-KEY", instanceID: "i-legacy",
            activatedAt: Date(timeIntervalSince1970: 1_000),
            lastValidatedAt: Date(timeIntervalSince1970: 1_000),
            provider: .lemonSqueezy)
        let store = InMemoryLicenseTokenStore(token: try storedJSON(legacy))
        let authority = StubLicenseAuthority(
            provider: .polar, validateResult: .confirmed(instanceID: "i-legacy"))
        let handler = LicenseKeyPurchaseHandler(
            store: store, authority: authority, instanceName: "Test Mac")

        let result = await handler.deactivate()
        guard case .networkUnavailable = result else {
            Issue.record(
                "expected .networkUnavailable when active authority cannot release old slot")
            return
        }
        #expect(store.load() == nil)
        #expect(await handler.currentTier() == .free)
        #expect(authority.deactivatedInstanceIDs.isEmpty)
    }

    @Test("Simulated provider shutdown (connection refused, HTML 404, 410 JSON) preserves Pro")
    func providerShutdownScenariosPreserveEntitlement() async throws {
        let stored = LicenseActivationRecord(
            licenseKey: "K", instanceID: "i-1",
            activatedAt: Date(timeIntervalSince1970: 0),
            lastValidatedAt: Date(timeIntervalSince1970: 0),
            provider: .lemonSqueezy)
        let due = Date(timeIntervalSince1970: LicenseEntitlementPolicy.revalidationInterval + 60)

        let shutdownTransports: [LemonSqueezyValidator.Transport] = [
            // 1. Connection refused / DNS gone.
            { _ in throw URLError(.cannotConnectToHost) },
            // 2. HTML 404 sunset page.
            { request in
                (
                    Data("<html><body>404 Not Found</body></html>".utf8),
                    HTTPURLResponse(
                        url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
                )
            },
            // 3. 410 Gone with a JSON shutdown message.
            { request in
                (
                    Data(#"{"error":"This API has been retired."}"#.utf8),
                    HTTPURLResponse(
                        url: request.url!, statusCode: 410, httpVersion: nil, headerFields: nil)!
                )
            }
        ]

        for transport in shutdownTransports {
            let store = InMemoryLicenseTokenStore(token: try storedJSON(stored))
            let handler = LicenseKeyPurchaseHandler(
                store: store,
                authority: LemonSqueezyValidator(transport: transport),
                instanceName: "Test Mac",
                now: { due })
            #expect(await handler.refreshIfNeeded() == .pro)
            #expect(handler.entitlement == .pro)
            #expect(store.load() != nil)
        }
    }
}

private final class StubLicenseAuthority: LicenseAuthority, @unchecked Sendable {
    private let lock = NSLock()
    let provider: LicenseProvider
    let validateResult: LicenseAuthorityResult
    private var _validateCalls = 0
    private var _deactivatedInstanceIDs: [String] = []

    var validateCalls: Int { lock.withLock { _validateCalls } }
    var deactivatedInstanceIDs: [String] { lock.withLock { _deactivatedInstanceIDs } }

    init(provider: LicenseProvider, validateResult: LicenseAuthorityResult) {
        self.provider = provider
        self.validateResult = validateResult
    }

    func activate(licenseKey: String, instanceName: String) async -> LicenseAuthorityResult {
        if licenseKey == "NEW-POLAR-KEY" {
            return .confirmed(instanceID: "polar-inst-1")
        }
        return .rejected(reason: "Rejected by stub")
    }

    func validate(licenseKey: String, instanceID: String) async -> LicenseAuthorityResult {
        lock.withLock { _validateCalls += 1 }
        return validateResult
    }

    func deactivate(licenseKey: String, instanceID: String) async -> LicenseAuthorityResult {
        lock.withLock { _deactivatedInstanceIDs.append(instanceID) }
        return .confirmed(instanceID: instanceID)
    }
}

/// A store that holds a record but refuses to forget it — the Keychain clear
/// fails. Revocation must still take Pro away.
private final class UnclearableLicenseTokenStore: LicenseTokenStore, @unchecked Sendable {
    struct ClearFailed: Error {}
    private var token: String?
    init(token: String?) { self.token = token }
    func load() -> String? { token }
    func save(_ token: String) throws { self.token = token }
    func clear() throws { throw ClearFailed() }
}

/// A store whose Keychain write always fails — exercises the activation path
/// where the key validates but its activation record cannot be persisted.
private struct FailingLicenseTokenStore: LicenseTokenStore {
    struct WriteFailed: Error {}
    func load() -> String? { nil }
    func save(_ token: String) throws { throw WriteFailed() }
    func clear() throws {}
}
