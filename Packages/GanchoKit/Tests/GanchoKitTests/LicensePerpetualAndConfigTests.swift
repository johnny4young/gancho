import Foundation
import Testing

@testable import GanchoKit

@Suite("Polar perpetual license and expiry parsing")
struct LicensePerpetualActivationTests {
    private static let testOrgID = "org-gancho-test-uuid"
    private static let testBenefitID = "benefit-gancho-pro-uuid"

    private static func transport(
        _ json: String, status: Int = 200
    ) -> PolarValidator.Transport {
        { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(json.utf8), response)
        }
    }

    private static func makeValidator(
        transport: @escaping PolarValidator.Transport,
        organizationID: String? = testOrgID,
        expectedBenefitID: String? = testBenefitID
    ) -> PolarValidator {
        PolarValidator(
            organizationID: organizationID,
            expectedBenefitID: expectedBenefitID,
            transport: transport)
    }

    @Test("Granted keys with a past expires_at confirm on both activate and validate")
    func grantedWithPastExpiresAtConfirms() async {
        // 2020-01-01T00:00:00Z
        let expectedExpiry = Date(timeIntervalSince1970: 1_577_836_800)
        let validateJSON =
            #"{"id":"lk-1","organization_id":"\#(Self.testOrgID)","benefit_id":"\#(Self.testBenefitID)","status":"granted","expires_at":"2020-01-01T00:00:00Z"}"#
        let validateResult = await Self.makeValidator(transport: Self.transport(validateJSON))
            .validate(licenseKey: "K", instanceID: "i-1")
        #expect(validateResult == .confirmed(instanceID: "i-1", updatesUntil: .set(expectedExpiry)))

        let activateJSON =
            #"{"id":"inst-42","license_key_id":"lk-1","license_key":{"id":"lk-1","organization_id":"\#(Self.testOrgID)","benefit_id":"\#(Self.testBenefitID)","status":"granted","expires_at":"2020-01-01T00:00:00Z"}}"#
        let activateResult = await Self.makeValidator(transport: Self.transport(activateJSON))
            .activate(licenseKey: "K", instanceName: "Mac")
        #expect(
            activateResult == .confirmed(instanceID: "inst-42", updatesUntil: .set(expectedExpiry)))
    }

    @Test("Polar microsecond ISO-8601 expires_at timestamps parse cleanly")
    func polarMicrosecondTimestampParses() async {
        // 2026-01-01T00:00:00.000000Z
        let expectedExpiry = Date(timeIntervalSince1970: 1_767_225_600)
        let validateJSON =
            #"{"id":"lk-1","organization_id":"\#(Self.testOrgID)","benefit_id":"\#(Self.testBenefitID)","status":"granted","expires_at":"2026-01-01T00:00:00.000000Z"}"#
        let result = await Self.makeValidator(transport: Self.transport(validateJSON))
            .validate(licenseKey: "K", instanceID: "i-1")
        #expect(result == .confirmed(instanceID: "i-1", updatesUntil: .set(expectedExpiry)))
    }

    @Test("Polar 404 expired validation preserves Pro while inactive 404 still rejects")
    func validateResourceNotFoundExpiryVsInactive() async {
        let expired404 = #"{"error":"ResourceNotFound","detail":"License key has expired."}"#
        let expiredResult = await Self.makeValidator(
            transport: Self.transport(expired404, status: 404)
        ).validate(licenseKey: "K", instanceID: "i-1")
        #expect(expiredResult == .confirmed(instanceID: "i-1", updatesUntil: .unchanged))

        let inactive404 =
            #"{"error":"ResourceNotFound","detail":"License key is no longer active."}"#
        let inactiveResult = await Self.makeValidator(
            transport: Self.transport(inactive404, status: 404)
        ).validate(licenseKey: "K", instanceID: "i-1")
        guard case .rejected = inactiveResult else {
            Issue.record("404 inactive key must reject on validate, got \(inactiveResult)")
            return
        }

        let arrayExpired404 =
            #"{"error":"ResourceNotFound","detail":[{"msg":"License key has expired."}]}"#
        let arrayResult = await Self.makeValidator(
            transport: Self.transport(arrayExpired404, status: 404)
        ).validate(licenseKey: "K", instanceID: "i-1")
        guard case .rejected = arrayResult else {
            Issue.record("array-shaped 404 detail must reject on validate, got \(arrayResult)")
            return
        }
    }

    @Test("Omitted expires_at stays unchanged while empty string is unreachable")
    func expiresAtPresenceSemantics() async {
        let omittedValidate =
            #"{"id":"lk-1","organization_id":"\#(Self.testOrgID)","benefit_id":"\#(Self.testBenefitID)","status":"granted"}"#
        let omittedValidateResult = await Self.makeValidator(
            transport: Self.transport(omittedValidate)
        ).validate(licenseKey: "K", instanceID: "i-1")
        #expect(omittedValidateResult == .confirmed(instanceID: "i-1", updatesUntil: .unchanged))

        let omittedActivate =
            #"{"id":"inst-42","license_key_id":"lk-1","license_key":{"id":"lk-1","organization_id":"\#(Self.testOrgID)","benefit_id":"\#(Self.testBenefitID)","status":"granted"}}"#
        let omittedActivateResult = await Self.makeValidator(
            transport: Self.transport(omittedActivate)
        ).activate(licenseKey: "K", instanceName: "Mac")
        #expect(
            omittedActivateResult == .confirmed(instanceID: "inst-42", updatesUntil: .unchanged))

        let emptyValidate =
            #"{"id":"lk-1","organization_id":"\#(Self.testOrgID)","benefit_id":"\#(Self.testBenefitID)","status":"granted","expires_at":""}"#
        let emptyValidateResult = await Self.makeValidator(
            transport: Self.transport(emptyValidate)
        ).validate(licenseKey: "K", instanceID: "i-1")
        guard case .unreachable = emptyValidateResult else {
            Issue.record(
                "empty expires_at string must be unreachable on validate, got \(emptyValidateResult)"
            )
            return
        }

        let emptyActivate =
            #"{"id":"inst-42","license_key_id":"lk-1","license_key":{"id":"lk-1","organization_id":"\#(Self.testOrgID)","benefit_id":"\#(Self.testBenefitID)","status":"granted","expires_at":""}}"#
        let emptyActivateResult = await Self.makeValidator(
            transport: Self.transport(emptyActivate)
        ).activate(licenseKey: "K", instanceName: "Mac")
        guard case .unreachable = emptyActivateResult else {
            Issue.record(
                "empty expires_at string must be unreachable on activate, got \(emptyActivateResult)"
            )
            return
        }
    }

    @Test("Unconfigured authority keeps Pro past offline grace and skips revalidation")
    func unconfiguredAuthorityPolicy() {
        let stored = LicenseActivationRecord(
            licenseKey: "K", instanceID: "i-1",
            activatedAt: Date(timeIntervalSince1970: 0),
            lastValidatedAt: Date(timeIntervalSince1970: 0))
        let wellPastGrace = Date(timeIntervalSince1970: LicenseEntitlementPolicy.offlineGrace * 2)
        #expect(
            LicenseEntitlementPolicy.entitlement(
                for: stored, now: wellPastGrace, activeProvider: .polar,
                isAuthorityConfigured: false) == .pro)
        #expect(
            !LicenseEntitlementPolicy.needsRevalidation(
                stored, now: wellPastGrace, activeProvider: .polar,
                isAuthorityConfigured: false))
    }

    @Test("LicenseActivationRecord decodes legacy JSON without updatesUntil and round-trips it")
    func updatesUntilCodableBackwardCompatibility() throws {
        let legacyJSON = """
            {"activatedAt":"2026-01-01T00:00:00Z","instanceID":"i-1",\
            "lastValidatedAt":"2026-01-01T00:00:00Z","licenseKey":"K-1","provider":"polar"}
            """
        let decodedLegacy = try JSONDecoder.license.decode(
            LicenseActivationRecord.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.updatesUntil == nil)

        // 2027-01-01T00:00:00Z
        let expiry = Date(timeIntervalSince1970: 1_798_761_600)
        let withExpiry = LicenseActivationRecord(
            licenseKey: "K-1", instanceID: "i-1",
            activatedAt: Date(timeIntervalSince1970: 1_767_225_600),
            lastValidatedAt: Date(timeIntervalSince1970: 1_767_225_600),
            provider: .polar,
            updatesUntil: expiry)
        let encoded = try JSONEncoder.license.encode(withExpiry)
        let decoded = try JSONDecoder.license.decode(LicenseActivationRecord.self, from: encoded)
        #expect(decoded == withExpiry)
        #expect(decoded.updatesUntil == expiry)
    }
}

@MainActor
@Suite("Unconfigured license handler and updatesUntil lifecycle")
struct LicensePerpetualHandlerTests {
    nonisolated private static let testOrgID = "org-gancho-test-uuid"
    nonisolated private static let testBenefitID = "benefit-gancho-pro-uuid"

    private func storedJSON(_ record: LicenseActivationRecord) throws -> String {
        String(bytes: try JSONEncoder.license.encode(record), encoding: .utf8)!
    }

    private func decodeSaved(_ store: InMemoryLicenseTokenStore) throws -> LicenseActivationRecord {
        try JSONDecoder.license.decode(
            LicenseActivationRecord.self, from: Data(try #require(store.load()).utf8))
    }

    @Test("Unconfigured build keeps existing Polar Pro past offline grace without networking")
    func unconfiguredBuildKeepsExistingPolarPro() async throws {
        let activatedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let now = activatedAt.addingTimeInterval(45 * 24 * 60 * 60)
        let stored = LicenseActivationRecord(
            licenseKey: "K-SECRET-OLD", instanceID: "i-secret-old",
            activatedAt: activatedAt, lastValidatedAt: activatedAt, provider: .polar)
        let store = InMemoryLicenseTokenStore(token: try storedJSON(stored))
        let diagnostics = DiagnosticLog()
        final class Counter: @unchecked Sendable { var calls = 0 }
        let counter = Counter()
        let validator = PolarValidator(
            organizationID: nil,
            expectedBenefitID: nil,
            transport: { request in
                counter.calls += 1
                return (
                    Data(),
                    HTTPURLResponse(
                        url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
                )
            })
        let handler = LicenseKeyPurchaseHandler(
            store: store, authority: validator, instanceName: "Test Mac",
            now: { now }, diagnostics: diagnostics)
        #expect(handler.entitlement == .pro)
        #expect(await handler.currentTier() == .pro)
        #expect(await handler.refreshIfNeeded() == .pro)
        #expect(await handler.refreshIfNeeded() == .pro)
        #expect(await handler.recheckNow() == .pro)
        #expect(await handler.recheckNow() == .pro)
        #expect(counter.calls == 0)
        #expect(diagnostics.entries.count == 1)
        let entry = try #require(diagnostics.entries.first)
        #expect(entry.category == "License")
        #expect(entry.at == now)
        #expect(!entry.message.contains("K-SECRET-OLD"))
        #expect(!entry.message.contains("i-secret-old"))
    }

    @Test("Unconfigured build logs no diagnostics for Free or legacy-provider records")
    func unconfiguredBuildLogsNothingForFreeOrLegacy() async throws {
        let validator = PolarValidator(
            organizationID: nil,
            expectedBenefitID: nil,
            transport: { _ in throw URLError(.notConnectedToInternet) })
        let freeDiagnostics = DiagnosticLog()
        let freeHandler = LicenseKeyPurchaseHandler(
            store: InMemoryLicenseTokenStore(), authority: validator,
            instanceName: "Test Mac", diagnostics: freeDiagnostics)
        #expect(await freeHandler.currentTier() == .free)
        #expect(await freeHandler.refreshIfNeeded() == .free)
        #expect(await freeHandler.recheckNow() == .free)
        #expect(freeDiagnostics.entries.isEmpty)

        let legacy = LicenseActivationRecord(
            licenseKey: "LEGACY-KEY", instanceID: "i-legacy",
            activatedAt: Date(timeIntervalSince1970: 0),
            lastValidatedAt: Date(timeIntervalSince1970: 0),
            provider: .lemonSqueezy)
        let legacyDiagnostics = DiagnosticLog()
        let legacyHandler = LicenseKeyPurchaseHandler(
            store: InMemoryLicenseTokenStore(token: try storedJSON(legacy)),
            authority: validator, instanceName: "Test Mac", diagnostics: legacyDiagnostics)
        #expect(await legacyHandler.currentTier() == .pro)
        #expect(await legacyHandler.refreshIfNeeded() == .pro)
        #expect(await legacyHandler.recheckNow() == .pro)
        #expect(legacyDiagnostics.entries.isEmpty)
    }

    @Test("Activation persists updatesUntil from granted expires_at")
    func activatePersistsUpdatesUntil() async throws {
        // 2027-01-01T00:00:00Z
        let expiry = Date(timeIntervalSince1970: 1_798_761_600)
        let json =
            #"{"id":"inst-99","license_key_id":"lk-99","label":"Test Mac","#
            + #""license_key":{"id":"lk-99","organization_id":"\#(Self.testOrgID)","#
            + #""benefit_id":"\#(Self.testBenefitID)","status":"granted","#
            + #""expires_at":"2027-01-01T00:00:00Z"}}"#
        let store = InMemoryLicenseTokenStore()
        let validator = PolarValidator(
            organizationID: Self.testOrgID,
            expectedBenefitID: Self.testBenefitID,
            transport: { request in
                (
                    Data(json.utf8),
                    HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            })
        let handler = LicenseKeyPurchaseHandler(
            store: store, authority: validator, instanceName: "Test Mac")
        #expect(await handler.activateResult(licenseKey: "GOOD-KEY") == .activated)
        let raw = try #require(store.load())
        let saved = try JSONDecoder.license.decode(
            LicenseActivationRecord.self, from: Data(raw.utf8))
        #expect(saved.updatesUntil == expiry)
    }

    @Test(
        "Refresh preserves Pro and updatesUntil across 200 expiry, 404 expired, omitted, and null"
    )
    func refreshUpdatesUntilLifecycle() async throws {
        // 2020-01-01T00:00:00Z
        let pastExpiry = Date(timeIntervalSince1970: 1_577_836_800)
        let activatedAt = Date(timeIntervalSince1970: 1_500_000_000)
        let times = [1_770_000_000.0, 1_770_086_400, 1_770_172_800, 1_770_259_200].map(
            Date.init(timeIntervalSince1970:))
        let initial = LicenseActivationRecord(
            licenseKey: "K", instanceID: "i-1",
            activatedAt: activatedAt, lastValidatedAt: activatedAt, provider: .polar)
        let store = InMemoryLicenseTokenStore(token: try storedJSON(initial))

        final class ClockBox: @unchecked Sendable { var now = Date(timeIntervalSince1970: 0) }
        final class StepBox: @unchecked Sendable {
            var status = 200
            var body = ""
        }
        let clock = ClockBox()
        let step = StepBox()
        let validator = PolarValidator(
            organizationID: Self.testOrgID, expectedBenefitID: Self.testBenefitID,
            transport: { request in
                (
                    Data(step.body.utf8),
                    HTTPURLResponse(
                        url: request.url!, statusCode: step.status, httpVersion: nil,
                        headerFields: nil)!
                )
            })
        let handler = LicenseKeyPurchaseHandler(
            store: store, authority: validator, instanceName: "Test Mac", now: { clock.now })
        let prefix =
            #"{"id":"lk-1","organization_id":"\#(Self.testOrgID)","benefit_id":"\#(Self.testBenefitID)","status":"granted""#
        let cases: [(Int, String, Date?)] = [
            (200, prefix + #","expires_at":"2020-01-01T00:00:00Z"}"#, pastExpiry),
            (404, #"{"error":"ResourceNotFound","detail":"License key has expired."}"#, pastExpiry),
            (200, prefix + "}", pastExpiry),
            (200, prefix + #","expires_at":null}"#, nil)
        ]
        for (index, item) in cases.enumerated() {
            clock.now = times[index]
            step.status = item.0
            step.body = item.1
            #expect(await handler.recheckNow() == .pro)
            let saved = try decodeSaved(store)
            #expect(saved.updatesUntil == item.2)
            #expect(saved.lastValidatedAt == times[index])
        }
        step.status = 404
        step.body = #"{"error":"ResourceNotFound","detail":"License key is no longer active."}"#
        #expect(await handler.recheckNow() == .free)
        #expect(store.load() == nil)
    }
}
