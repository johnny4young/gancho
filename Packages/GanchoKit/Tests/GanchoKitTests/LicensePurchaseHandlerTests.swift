import Foundation
import Testing

@testable import GanchoKit

@MainActor
@Suite("Direct-download license purchase handler")
struct LicensePurchaseHandlerTests {
    nonisolated private static let testOrgID = "org-gancho-test-uuid"
    nonisolated private static let testBenefitID = "benefit-gancho-pro-uuid"

    private static func makeValidator(
        transport: @escaping PolarValidator.Transport
    ) -> PolarValidator {
        PolarValidator(
            organizationID: testOrgID,
            expectedBenefitID: testBenefitID,
            transport: transport)
    }

    private func service(activated: Bool) -> LicenseActivationService {
        let status = activated ? 200 : 404
        let json =
            activated
            ? #"{"id":"inst-99","license_key_id":"lk-99","label":"Test Mac","#
                + #""license_key":{"id":"lk-99","organization_id":"\#(Self.testOrgID)","#
                + #""benefit_id":"\#(Self.testBenefitID)","status":"granted","expires_at":null}}"#
            : #"{"error":"ResourceNotFound","detail":"License key not found."}"#
        let transport: PolarValidator.Transport = { request in
            (
                Data(json.utf8),
                HTTPURLResponse(
                    url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            )
        }
        return LicenseActivationService(validator: Self.makeValidator(transport: transport))
    }

    private func handler(
        store: any LicenseTokenStore, activated: Bool
    ) -> LicenseKeyPurchaseHandler {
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

    @Test("A key Polar rejects leaves the user Free")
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

    @Test("A key Polar rejects reports .invalidKey, not a network error")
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
        let transport: PolarValidator.Transport = { _ in
            throw URLError(.notConnectedToInternet)
        }
        let handler = LicenseKeyPurchaseHandler(
            store: InMemoryLicenseTokenStore(),
            activation: LicenseActivationService(
                validator: Self.makeValidator(transport: transport)),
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
        #expect(await handler.currentTier() == .free)
    }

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
        let transport: PolarValidator.Transport = { request in
            (
                Data(
                    #"{"id":"lk-1","organization_id":"\#(Self.testOrgID)","benefit_id":"\#(Self.testBenefitID)","status":"revoked"}"#
                        .utf8),
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
        let later = Date(
            timeIntervalSince1970: LicenseEntitlementPolicy.revalidationInterval + 1)
        let handler = LicenseKeyPurchaseHandler(
            store: store,
            activation: LicenseActivationService(
                validator: Self.makeValidator(transport: transport), now: { later }),
            instanceName: "Test Mac", now: { later })

        #expect(await handler.currentTier() == .pro)
        #expect(await handler.refreshIfNeeded() == .free)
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
            let transport: PolarValidator.Transport = { request in
                (
                    Data(#"{"status":"revoked","detail":"License key is disabled."}"#.utf8),
                    HTTPURLResponse(
                        url: request.url!, statusCode: status,
                        httpVersion: nil, headerFields: nil)!
                )
            }
            let handler = LicenseKeyPurchaseHandler(
                store: store,
                activation: LicenseActivationService(
                    validator: Self.makeValidator(transport: transport), now: { later }),
                instanceName: "Test Mac", now: { later })

            #expect(await handler.refreshIfNeeded() == .pro)
            #expect(store.load() == encoded)
            #expect(await handler.currentTier() == .pro)
        }
    }

    @Test("A refunded license delivered as a 4xx denial revokes and clears")
    func fourXXDenialRevokesStoredLicense() async throws {
        let stored = LicenseActivationRecord(
            licenseKey: "K", instanceID: "i-1",
            activatedAt: Date(timeIntervalSince1970: 0),
            lastValidatedAt: Date(timeIntervalSince1970: 0))
        let store = InMemoryLicenseTokenStore(token: try storedJSON(stored))
        let later = Date(
            timeIntervalSince1970: LicenseEntitlementPolicy.revalidationInterval + 1)
        let transport: PolarValidator.Transport = { request in
            (
                Data(#"{"error":"NotPermitted","detail":"License key is disabled."}"#.utf8),
                HTTPURLResponse(
                    url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!
            )
        }
        let handler = LicenseKeyPurchaseHandler(
            store: store,
            activation: LicenseActivationService(
                validator: Self.makeValidator(transport: transport), now: { later }),
            instanceName: "Test Mac", now: { later })

        #expect(await handler.refreshIfNeeded() == .free)
        #expect(store.load() == nil)
        #expect(await handler.currentTier() == .free)
    }

    @Test("Check again revalidates immediately, even when not due")
    func recheckIgnoresTheSchedule() async throws {
        let stamp = Date(timeIntervalSince1970: 1_000)
        let stored = LicenseActivationRecord(
            licenseKey: "K", instanceID: "i-1",
            activatedAt: stamp, lastValidatedAt: stamp)
        #expect(!LicenseEntitlementPolicy.needsRevalidation(stored, now: stamp))

        final class Box: @unchecked Sendable { var calls = 0 }
        let box = Box()
        let transport: PolarValidator.Transport = { request in
            box.calls += 1
            return (
                Data(
                    #"{"id":"lk-1","organization_id":"\#(Self.testOrgID)","benefit_id":"\#(Self.testBenefitID)","status":"disabled"}"#
                        .utf8),
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
        let store = InMemoryLicenseTokenStore(token: try storedJSON(stored))
        let handler = LicenseKeyPurchaseHandler(
            store: store,
            activation: LicenseActivationService(
                validator: Self.makeValidator(transport: transport), now: { stamp }),
            instanceName: "Test Mac", now: { stamp })

        #expect(await handler.refreshIfNeeded() == .pro)
        #expect(box.calls == 0)
        #expect(await handler.recheckNow() == .free)
        #expect(box.calls == 1)
    }

    @Test("Deactivation drops Pro locally even when Polar is unreachable")
    func deactivateClearsLocallyWhenOffline() async throws {
        let stored = LicenseActivationRecord(
            licenseKey: "K", instanceID: "i-1",
            activatedAt: Date(timeIntervalSince1970: 0),
            lastValidatedAt: Date(timeIntervalSince1970: 0))
        let store = InMemoryLicenseTokenStore(token: try storedJSON(stored))
        let soon = Date(timeIntervalSince1970: 60)
        let handler = LicenseKeyPurchaseHandler(
            store: store,
            activation: LicenseActivationService(
                validator: Self.makeValidator(transport: { _ in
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

    @Test("Deactivating an already-released slot reads as a clean release")
    func deactivateAlreadyReleasedSlotIsClean() async throws {
        let stored = LicenseActivationRecord(
            licenseKey: "K", instanceID: "i-1",
            activatedAt: Date(timeIntervalSince1970: 0),
            lastValidatedAt: Date(timeIntervalSince1970: 0))
        let store = InMemoryLicenseTokenStore(token: try storedJSON(stored))
        let soon = Date(timeIntervalSince1970: 60)
        let transport: PolarValidator.Transport = { request in
            (
                Data(#"{"error":"ResourceNotFound","detail":"Activation not found."}"#.utf8),
                HTTPURLResponse(
                    url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            )
        }
        let handler = LicenseKeyPurchaseHandler(
            store: store,
            activation: LicenseActivationService(
                validator: Self.makeValidator(transport: transport), now: { soon }),
            instanceName: "Test Mac", now: { soon })

        #expect(await handler.currentTier() == .pro)
        #expect(await handler.deactivate() == .activated)
        #expect(store.load() == nil)
        #expect(await handler.currentTier() == .free)
    }
}

private final class UnclearableLicenseTokenStore: LicenseTokenStore, @unchecked Sendable {
    struct ClearFailed: Error {}
    private var token: String?
    init(token: String?) { self.token = token }
    func load() -> String? { token }
    func save(_ token: String) throws { self.token = token }
    func clear() throws { throw ClearFailed() }
}

private struct FailingLicenseTokenStore: LicenseTokenStore {
    struct WriteFailed: Error {}
    func load() -> String? { nil }
    func save(_ token: String) throws { throw WriteFailed() }
    func clear() throws {}
}
