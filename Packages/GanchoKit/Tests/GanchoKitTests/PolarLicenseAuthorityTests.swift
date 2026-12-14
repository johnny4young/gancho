import Foundation
import Synchronization
import Testing

@testable import GanchoKit

@Suite("PolarLicenseAuthority — activation, validation, deactivation, and factory")
struct PolarLicenseAuthorityTests {
    private let orgID = "org-gancho-live"
    private let benefitID = "ben-gancho-pro"

    private func httpResponse(status: Int, body: String) -> (Data, URLResponse) {
        let url = PolarLicenseAuthority.defaultEndpoint
        let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
    }

    @Test("Activate confirms only when org, benefit, and status match pinned Gancho Pro identity")
    func activatePinsOrgAndBenefit() async {
        let matching = PolarLicenseAuthority(
            organizationID: orgID,
            benefitID: benefitID,
            transport: { request in
                #expect(request.url?.lastPathComponent == "activate")
                let body = try #require(request.httpBody)
                let json = try #require(
                    JSONSerialization.jsonObject(with: body) as? [String: String])
                #expect(json["key"] == "POLAR-1234")
                #expect(json["organization_id"] == self.orgID)
                #expect(json["label"] == "Gancho Mac · 7F3A")
                return self.httpResponse(
                    status: 200,
                    body: """
                        {
                          "id": "act-99",
                          "license_key": {
                            "organization_id": "org-gancho-live",
                            "benefit_id": "ben-gancho-pro",
                            "status": "granted"
                          }
                        }
                        """)
            })

        let confirmed = await matching.activate(
            licenseKey: "POLAR-1234", instanceName: "Gancho Mac · 7F3A")
        #expect(confirmed == .confirmed(instanceID: "act-99"))

        let foreignBenefit = PolarLicenseAuthority(
            organizationID: orgID,
            benefitID: benefitID,
            transport: { _ in
                self.httpResponse(
                    status: 200,
                    body: """
                        {
                          "id": "act-foreign",
                          "license_key": {
                            "organization_id": "org-gancho-live",
                            "benefit_id": "ben-other-product",
                            "status": "granted"
                          }
                        }
                        """)
            })
        guard
            case .rejected = await foreignBenefit.activate(
                licenseKey: "POLAR-OTHER", instanceName: "Gancho Mac · 7F3A")
        else {
            Issue.record("expected rejection for foreign benefit")
            return
        }
    }

    @Test("Activate rejects typed 403 NotPermitted responses")
    func activateRejectsTypedNotPermitted() async {
        let notPermitted = PolarLicenseAuthority(
            organizationID: orgID,
            benefitID: benefitID,
            transport: { _ in
                self.httpResponse(
                    status: 403,
                    body: #"{"error":"NotPermitted","detail":"Activation limit reached"}"#)
            })
        guard
            case .rejected(let reason) = await notPermitted.activate(
                licenseKey: "POLAR-FULL", instanceName: "Gancho Mac · 7F3A")
        else {
            Issue.record("expected rejection on typed 403 NotPermitted during activate")
            return
        }
        #expect(reason == "Activation limit reached")
    }

    @Test(
        "Validate revokes on typed denials and preserves grace on 422, 403, bare 404, or absent identity"
    )
    func validateRevocationVsGrace() async {
        let revokedAuthority = PolarLicenseAuthority(
            organizationID: orgID,
            benefitID: benefitID,
            transport: { _ in
                self.httpResponse(
                    status: 200,
                    body: """
                        {"organization_id":"org-gancho-live","benefit_id":"ben-gancho-pro","status":"revoked"}
                        """)
            })
        guard case .rejected = await revokedAuthority.validate(licenseKey: "K", instanceID: "A")
        else {
            Issue.record("expected rejection on revoked status")
            return
        }

        // Typed ResourceNotFound 404 revokes.
        let typed404 = PolarLicenseAuthority(
            organizationID: orgID,
            benefitID: benefitID,
            transport: { _ in
                self.httpResponse(
                    status: 404,
                    body: #"{"error":"ResourceNotFound","detail":"License key not found"}"#)
            })
        guard case .rejected(let reason) = await typed404.validate(licenseKey: "K", instanceID: "A")
        else {
            Issue.record("expected rejection on typed ResourceNotFound 404")
            return
        }
        #expect(reason == "License key not found")

        // Bare FastAPI route 404, 422 validation error, 403 proxy/WAF, 410 Gone, and missing identity all preserve grace.
        let unreachableCases: [(Int, String)] = [
            (404, #"{"detail":"Not Found"}"#),
            (404, "<html>Not Found</html>"),
            (422, #"{"detail":[{"msg":"field required"}]}"#),
            (403, #"{"error":"NotPermitted","detail":"WAF"}"#),
            (410, "Gone"),
            (200, #"{"status":"granted"}"#)
        ]
        for (status, body) in unreachableCases {
            let authority = PolarLicenseAuthority(
                organizationID: orgID,
                benefitID: benefitID,
                transport: { _ in self.httpResponse(status: status, body: body) })
            guard case .unreachable = await authority.validate(licenseKey: "K", instanceID: "A")
            else {
                Issue.record("expected unreachable for HTTP \(status) \(body)")
                return
            }
        }
    }

    @Test(
        "Deactivate confirms on 204, rejects on typed ResourceNotFound 404, and stays unreachable on 422"
    )
    func deactivateOutcomes() async {
        let ok = PolarLicenseAuthority(
            organizationID: orgID,
            benefitID: benefitID,
            transport: { _ in self.httpResponse(status: 204, body: "") })
        #expect(
            await ok.deactivate(licenseKey: "K", instanceID: "A") == .confirmed(instanceID: "A"))

        let missing = PolarLicenseAuthority(
            organizationID: orgID,
            benefitID: benefitID,
            transport: { _ in
                self.httpResponse(
                    status: 404,
                    body: #"{"error":"ResourceNotFound","detail":"Activation not found"}"#)
            })
        guard case .rejected = await missing.deactivate(licenseKey: "K", instanceID: "A") else {
            Issue.record("expected rejected on typed 404")
            return
        }

        let schemaMismatch = PolarLicenseAuthority(
            organizationID: orgID,
            benefitID: benefitID,
            transport: { _ in
                self.httpResponse(status: 422, body: #"{"detail":[{"msg":"bad field"}]}"#)
            })
        guard case .unreachable = await schemaMismatch.deactivate(licenseKey: "K", instanceID: "A")
        else {
            Issue.record("expected unreachable on 422")
            return
        }
    }

    @Test("DirectDownloadAuthorityFactory selects Polar and checkout URL only when expanded")
    func factorySelection() {
        let empty = DirectDownloadAuthorityFactory.makeAuthority(
            infoDictionary: [:], transport: { _ in self.httpResponse(status: 200, body: "{}") })
        #expect(empty.provider == .lemonSqueezy)
        #expect(
            DirectDownloadAuthorityFactory.checkoutURL(from: [:]) == LemonSqueezyStore.checkoutURL)

        let unexpanded = DirectDownloadAuthorityFactory.makeAuthority(
            infoDictionary: [
                DirectDownloadAuthorityFactory.polarOrganizationIDKey:
                    "$(GANCHO_POLAR_ORGANIZATION_ID)",
                DirectDownloadAuthorityFactory.polarBenefitIDKey: "$(GANCHO_POLAR_PRO_BENEFIT_ID)"
            ],
            transport: { _ in self.httpResponse(status: 200, body: "{}") })
        #expect(unexpanded.provider == .lemonSqueezy)

        let info: [String: Any] = [
            DirectDownloadAuthorityFactory.polarOrganizationIDKey: orgID,
            DirectDownloadAuthorityFactory.polarBenefitIDKey: benefitID,
            DirectDownloadAuthorityFactory.polarCheckoutURLKey: "https://buy.polar.sh/gancho-pro"
        ]
        let configured = DirectDownloadAuthorityFactory.makeAuthority(
            infoDictionary: info, transport: { _ in self.httpResponse(status: 200, body: "{}") })
        #expect(configured.provider == .polar)
        #expect(
            DirectDownloadAuthorityFactory.checkoutURL(from: info).absoluteString
                == "https://buy.polar.sh/gancho-pro")
    }

    @MainActor
    @Test(
        "Switching build authority to Polar keeps existing Lemon Squeezy Pro without calling Polar")
    func polarBuildPreservesLegacyLemonSqueezyPro() async throws {
        let polarCalled = Mutex(false)
        let polar = PolarLicenseAuthority(
            organizationID: orgID,
            benefitID: benefitID,
            transport: { _ in
                polarCalled.withLock { $0 = true }
                return self.httpResponse(
                    status: 404,
                    body: #"{"error":"ResourceNotFound","detail":"Not found"}"#)
            })
        let store = InMemoryLicenseTokenStore()
        let oldDate = Date(timeIntervalSince1970: 1_700_000_000)
        let encoded = try JSONEncoder.license.encode(
            LicenseActivationRecord(
                licenseKey: "LS-KEY-OLD",
                instanceID: "ls-inst-1",
                activatedAt: oldDate,
                lastValidatedAt: oldDate,
                provider: .lemonSqueezy,
                instanceName: "Gancho Mac · 9A2B"))
        try store.save(try #require(String(bytes: encoded, encoding: .utf8)))

        let now = oldDate.addingTimeInterval(90 * 24 * 60 * 60)
        let handler = LicenseKeyPurchaseHandler(
            store: store,
            authority: polar,
            instanceName: "Gancho Mac · 7F3A",
            now: { now })

        #expect(handler.activeProvider == .polar)
        #expect(handler.needsMigration)
        #expect(handler.entitlement == .pro)
        #expect(await handler.refreshIfNeeded() == .pro)
        #expect(!polarCalled.withLock { $0 })
    }
}
