import Foundation
import Testing

@testable import GanchoKit

@Suite("Polar license activation")
struct LicenseActivationTests {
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

    private static let activatedJSON =
        #"{"id":"inst-42","license_key_id":"lk-1","label":"Mac","#
        + #""license_key":{"id":"lk-1","organization_id":"\#(testOrgID)","#
        + #""benefit_id":"\#(testBenefitID)","status":"granted","expires_at":null}}"#

    private static let validJSON =
        #"{"id":"lk-1","organization_id":"\#(testOrgID)","#
        + #""benefit_id":"\#(testBenefitID)","status":"granted","expires_at":null,"#
        + #""activation":{"id":"i-1","label":"Mac"}}"#

    @Test("Polar configuration ignores empty and unexpanded Info.plist placeholders")
    func polarConfigurationNormalization() {
        #expect(PolarConfiguration.normalizedValue(nil) == nil)
        #expect(PolarConfiguration.normalizedValue("") == nil)
        #expect(PolarConfiguration.normalizedValue("  \n ") == nil)
        #expect(PolarConfiguration.normalizedValue("$(GANCHO_POLAR_ORGANIZATION_ID)") == nil)
        #expect(PolarConfiguration.normalizedValue("${GANCHO_POLAR_ORGANIZATION_ID}") == nil)
        #expect(PolarConfiguration.normalizedValue(" org-123 ") == "org-123")
    }

    @Test("PolarStore uses a trusted HTTPS checkout URL or falls back to pricing")
    func polarStoreCheckoutURL() {
        #expect(
            PolarStore.checkoutURL(configuredURL: "https://buy.polar.sh/polar_cl_test")
                .absoluteString == "https://buy.polar.sh/polar_cl_test")
        for invalid in [
            nil, "", " ", "$(GANCHO_POLAR_CHECKOUT_URL)",
            "http://buy.polar.sh/insecure", "https://user:pass@buy.polar.sh/x"
        ] {
            #expect(
                PolarStore.checkoutURL(configuredURL: invalid) == PolarStore.fallbackCheckoutURL)
        }
    }

    @Test("An active license key yields the activation id Polar assigned")
    func activated() async {
        let validator = Self.makeValidator(transport: Self.transport(Self.activatedJSON))
        let result = await validator.activate(licenseKey: "K-1", instanceName: "Mac")
        #expect(result == .confirmed(instanceID: "inst-42", updatesUntil: .set(nil)))
    }

    @Test("Missing Polar org or benefit pins fail closed on activation and keep grace on validate")
    func unconfiguredPinsFailClosed() async {
        let unconfigured = Self.makeValidator(
            transport: Self.transport(Self.activatedJSON),
            organizationID: nil,
            expectedBenefitID: nil)
        guard case .rejected = await unconfigured.activate(licenseKey: "K", instanceName: "Mac")
        else {
            Issue.record("unconfigured build must reject activation before networking")
            return
        }
        guard case .unreachable = await unconfigured.validate(licenseKey: "K", instanceID: "i-1")
        else {
            Issue.record("unconfigured build must preserve grace on validate")
            return
        }
    }

    @Test("An unknown or inactive key is rejected with the server's reason")
    func rejected() async {
        let json = #"{"error":"ResourceNotFound","detail":"License key not found."}"#
        let validator = Self.makeValidator(transport: Self.transport(json, status: 404))
        let result = await validator.activate(licenseKey: "bad", instanceName: "Mac")
        #expect(result == .rejected(reason: "License key not found."))
    }

    @Test("A 4xx denial body rejects an activation with the server's reason")
    func activationClientErrorsReject() async {
        for status in [400, 403, 404, 422] {
            let validator = Self.makeValidator(
                transport: Self.transport(
                    #"{"error":"NotPermitted","detail":"License key activation limit reached."}"#,
                    status: status))
            #expect(
                await validator.activate(licenseKey: "bad", instanceName: "Mac")
                    == .rejected(reason: "License key activation limit reached."))
        }
    }

    @Test("Unrecognized or unreadable 4xx bodies are unreachable")
    func ambiguous4xxFailuresAreUnreachable() async {
        for (body, status) in [
            (#"{"detail":"   "}"#, 422),
            ("not-json", 400),
            (#"{}"#, 404)
        ] {
            let validator = Self.makeValidator(transport: Self.transport(body, status: status))
            guard
                case .unreachable = await validator.activate(
                    licenseKey: "K", instanceName: "Mac")
            else {
                Issue.record("ambiguous activation HTTP \(status) must be retriable")
                return
            }
            guard
                case .unreachable = await validator.validate(
                    licenseKey: "K", instanceID: "i-1")
            else {
                Issue.record("ambiguous validate HTTP \(status) must preserve grace")
                return
            }
        }
    }

    @Test("A response with no HTTP status is judged by its body")
    func statuslessResponseIsJudgedByBody() async {
        let validator = Self.makeValidator(transport: { request in
            let response = URLResponse(
                url: request.url!, mimeType: "application/json",
                expectedContentLength: 2, textEncodingName: "utf-8")
            return (Data(#"{}"#.utf8), response)
        })
        guard case .unreachable = await validator.validate(licenseKey: "K", instanceID: "i-1")
        else {
            Issue.record("an unrecognized body must keep grace, status or not")
            return
        }
    }

    @Test("A malformed success body is unreachable")
    func malformedSuccessBodyIsUnreachable() async {
        let validator = Self.makeValidator(transport: Self.transport("not-json"))
        guard case .unreachable = await validator.validate(licenseKey: "K", instanceID: "i-1")
        else {
            Issue.record("a malformed 2xx body must preserve grace")
            return
        }
    }

    @Test("A transport failure surfaces as unreachable, never a crash")
    func unreachable() async {
        let validator = Self.makeValidator(transport: { _ in
            throw URLError(.notConnectedToInternet)
        })
        guard case .unreachable = await validator.activate(licenseKey: "K", instanceName: "Mac")
        else {
            Issue.record("expected unreachable")
            return
        }
    }

    @Test("Each endpoint posts JSON fields to its Polar Customer Portal path")
    func requestShape() async {
        final class Box: @unchecked Sendable { var requests: [URLRequest] = [] }
        let box = Box()
        let validator = Self.makeValidator(transport: { request in
            box.requests.append(request)
            let body =
                request.url?.lastPathComponent == "activate"
                ? Self.activatedJSON : Self.validJSON
            return (
                Data(body.utf8),
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        })
        _ = await validator.activate(licenseKey: "ABC", instanceName: "My Mac")
        _ = await validator.validate(licenseKey: "ABC", instanceID: "i-1")

        let bodies = box.requests.map {
            String(bytes: $0.httpBody ?? Data(), encoding: .utf8) ?? ""
        }
        #expect(box.requests.allSatisfy { $0.httpMethod == "POST" })
        #expect(
            box.requests.allSatisfy {
                $0.value(forHTTPHeaderField: "Content-Type") == "application/json"
            })
        #expect(box.requests.first?.url?.lastPathComponent == "activate")
        #expect(box.requests.last?.url?.lastPathComponent == "validate")
        #expect(
            bodies.first
                == #"{"key":"ABC","label":"My Mac","organization_id":"org-gancho-test-uuid"}"#)
        #expect(
            bodies.last
                == #"{"activation_id":"i-1","key":"ABC","organization_id":"org-gancho-test-uuid"}"#
        )
    }

    @Test("Activation records what Polar issued, stamped with the clock")
    func serviceRecordsActivation() async {
        let stamp = Date(timeIntervalSince1970: 1_000)
        let service = LicenseActivationService(
            validator: Self.makeValidator(transport: Self.transport(Self.activatedJSON)),
            now: { stamp })
        let outcome = await service.activate(licenseKey: "K", instanceName: "Mac")
        #expect(
            outcome
                == .activated(
                    LicenseActivationRecord(
                        licenseKey: "K", instanceID: "inst-42",
                        activatedAt: stamp, lastValidatedAt: stamp, instanceName: "Mac")))
    }

    @Test("A rejected key never produces a record")
    func rejectedKeyProducesNoRecord() async {
        let json = #"{"error":"NotPermitted","detail":"refunded"}"#
        let service = LicenseActivationService(
            validator: Self.makeValidator(transport: Self.transport(json, status: 403)))
        #expect(
            await service.activate(licenseKey: "K", instanceName: "Mac")
                == .rejected(reason: "refunded"))
    }

    @Test("A confirmed refresh advances the grace clock without changing identity")
    func refreshConfirms() async {
        let activated = Date(timeIntervalSince1970: 0)
        let checked = Date(timeIntervalSince1970: 9_000)
        let service = LicenseActivationService(
            validator: Self.makeValidator(transport: Self.transport(Self.validJSON)),
            now: { checked })
        let record = LicenseActivationRecord(
            licenseKey: "K", instanceID: "i-1",
            activatedAt: activated, lastValidatedAt: activated)
        guard case .confirmed(let refreshed) = await service.refresh(record) else {
            Issue.record("expected confirmed")
            return
        }
        #expect(refreshed.lastValidatedAt == checked)
        #expect(refreshed.activatedAt == activated)
        #expect(refreshed.instanceID == "i-1")
    }

    @Test("A decodable but unrecognized body is unreachable, never a rejection")
    func unrecognizedBodyDoesNotRevoke() async {
        for json in [#"{}"#, #"{"activation":{"id":"i-1"}}"#, #"{"meta":{"page":1}}"#] {
            let validator = Self.makeValidator(transport: Self.transport(json))
            guard case .unreachable = await validator.validate(licenseKey: "K", instanceID: "i-1")
            else {
                Issue.record("unrecognized body \(json) must not revoke")
                return
            }
        }
    }

    @Test("An activation payload without an activation id is unreachable")
    func successWithoutInstanceIsUnreachable() async {
        let validator = Self.makeValidator(
            transport: Self.transport(#"{"license_key":{"status":"granted"}}"#))
        guard case .unreachable = await validator.activate(licenseKey: "K", instanceName: "Mac")
        else {
            Issue.record("a payload with no activation id must not be treated as activated")
            return
        }
    }

    @Test("Revoked and disabled keys reject on validate and activate")
    func explicitRevokedOrDisabledRejects() async {
        for json in [
            #"{"id":"lk-1","organization_id":"\#(Self.testOrgID)","benefit_id":"\#(Self.testBenefitID)","status":"revoked"}"#,
            #"{"id":"lk-1","organization_id":"\#(Self.testOrgID)","benefit_id":"\#(Self.testBenefitID)","status":"disabled"}"#
        ] {
            let validator = Self.makeValidator(transport: Self.transport(json))
            guard case .rejected = await validator.validate(licenseKey: "K", instanceID: "i-1")
            else {
                Issue.record("revoked/disabled payload \(json) must reject on validate")
                return
            }
        }
        for json in [
            #"{"id":"inst-42","license_key_id":"lk-1","license_key":{"id":"lk-1","organization_id":"\#(Self.testOrgID)","benefit_id":"\#(Self.testBenefitID)","status":"revoked"}}"#,
            #"{"id":"inst-42","license_key_id":"lk-1","license_key":{"id":"lk-1","organization_id":"\#(Self.testOrgID)","benefit_id":"\#(Self.testBenefitID)","status":"disabled"}}"#
        ] {
            let validator = Self.makeValidator(transport: Self.transport(json))
            guard case .rejected = await validator.activate(licenseKey: "K", instanceName: "Mac")
            else {
                Issue.record("revoked/disabled payload \(json) must reject on activate")
                return
            }
        }
    }

    @Test("Deactivation posts JSON to /deactivate and confirms HTTP 204 No Content")
    func deactivateShapeAndResult() async {
        final class Box: @unchecked Sendable { var request: URLRequest? }
        let box = Box()
        let validator = Self.makeValidator(transport: { request in
            box.request = request
            return (
                Data(),
                HTTPURLResponse(
                    url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!
            )
        })
        let result = await validator.deactivate(licenseKey: "ABC", instanceID: "i-1")
        let body = String(bytes: box.request?.httpBody ?? Data(), encoding: .utf8) ?? ""
        #expect(box.request?.url?.lastPathComponent == "deactivate")
        #expect(
            body
                == #"{"activation_id":"i-1","key":"ABC","organization_id":"org-gancho-test-uuid"}"#
        )
        #expect(result == .confirmed(instanceID: "i-1"))
    }

    // MARK: - Organization / benefit identity pinning

    @Test("A valid key for another organization or sibling benefit activates nothing")
    func foreignKeyDoesNotActivate() async {
        for json in [
            #"{"id":"inst-42","license_key_id":"lk-1","license_key":{"id":"lk-1","organization_id":"other-org","benefit_id":"\#(Self.testBenefitID)","status":"granted"}}"#,
            #"{"id":"inst-42","license_key_id":"lk-1","license_key":{"id":"lk-1","organization_id":"\#(Self.testOrgID)","benefit_id":"other-benefit","status":"granted"}}"#
        ] {
            let validator = Self.makeValidator(transport: Self.transport(json))
            #expect(
                await validator.activate(licenseKey: "K", instanceName: "Mac")
                    == .rejected(reason: "That license key is not a Gancho Pro license"))
        }
    }

    @Test("An activation answer with no identity activates nothing")
    func identitylessActivationFailsClosed() async {
        let validator = Self.makeValidator(
            transport: Self.transport(
                #"{"id":"inst-42","license_key":{"id":"lk-1","status":"granted"}}"#))
        guard
            case .rejected = await validator.activate(licenseKey: "K", instanceName: "Mac")
        else {
            Issue.record("an identity-less activation must fail closed")
            return
        }
    }

    @Test("Refresh revokes a key that names a foreign organization or benefit")
    func refreshRevokesForeignKey() async {
        let json =
            #"{"id":"lk-1","organization_id":"other-org","benefit_id":"other-benefit","status":"granted"}"#
        let service = LicenseActivationService(
            validator: Self.makeValidator(transport: Self.transport(json)))
        let record = LicenseActivationRecord(
            licenseKey: "K", instanceID: "i-1",
            activatedAt: .init(timeIntervalSince1970: 0),
            lastValidatedAt: .init(timeIntervalSince1970: 0))
        #expect(
            await service.refresh(record)
                == .revoked(reason: "That license key is not a Gancho Pro license"))
    }

    @Test("Refresh keeps grace when a granted answer omits org or benefit identity")
    func refreshWithoutIdentityKeepsGrace() async {
        for json in [
            #"{"id":"lk-1","status":"granted"}"#,
            #"{"id":"lk-1","organization_id":"\#(Self.testOrgID)","status":"granted"}"#
        ] {
            let validator = Self.makeValidator(transport: Self.transport(json))
            guard
                case .unreachable = await validator.validate(licenseKey: "K", instanceID: "i-1")
            else {
                Issue.record("identity-less validity \(json) must keep grace, not revoke")
                return
            }
        }
    }

    @Test("Polar saying revoked revokes; an unreachable network does not")
    func refreshDistinguishesRevocationFromOutage() async {
        let record = LicenseActivationRecord(
            licenseKey: "K", instanceID: "i-1",
            activatedAt: .init(timeIntervalSince1970: 0),
            lastValidatedAt: .init(timeIntervalSince1970: 0))

        let revoking = LicenseActivationService(
            validator: Self.makeValidator(
                transport: Self.transport(
                    #"{"error":"NotPermitted","detail":"License key is disabled."}"#,
                    status: 403)))
        #expect(
            await revoking.refresh(record) == .revoked(reason: "License key is disabled."))

        let offline = LicenseActivationService(
            validator: Self.makeValidator(transport: { _ in
                throw URLError(.notConnectedToInternet)
            }))
        guard case .unreachable = await offline.refresh(record) else {
            Issue.record("an outage must never revoke")
            return
        }
    }
}

@Suite("Polar validator hardening")
struct PolarValidatorHardeningTests {
    private static let testOrgID = "org-gancho-test-uuid"
    private static let testBenefitID = "benefit-gancho-pro-uuid"

    private static let activatedJSON = """
        {"id":"inst-42","license_key_id":"lk-42","label":"Mac",
         "license_key":{"id":"lk-42","organization_id":"\(testOrgID)",
         "benefit_id":"\(testBenefitID)","status":"granted","expires_at":null}}
        """

    private static func transport(
        _ body: String, status: Int = 200
    ) -> PolarValidator.Transport {
        { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
    }

    @Test("Server, proxy, timeout, and rate-limit errors are unreachable, even with a denial body")
    func outageStatusesNeverRevoke() async {
        let body = #"{"status":"revoked","detail":"License key is disabled."}"#
        for status in [302, 401, 407, 408, 429, 500, 502, 503] {
            let validator = PolarValidator(
                organizationID: Self.testOrgID,
                expectedBenefitID: Self.testBenefitID,
                transport: Self.transport(body, status: status))
            guard
                case .unreachable = await validator.validate(
                    licenseKey: "K", instanceID: "i-1")
            else {
                Issue.record("HTTP \(status) must not revoke an existing entitlement")
                return
            }
        }
    }

    @Test("Validate revokes on Polar's own 404 and preserves grace on any other 404")
    func onlyResourceNotFoundRevokesOn404() async {
        let own404 = PolarValidator(
            organizationID: Self.testOrgID,
            expectedBenefitID: Self.testBenefitID,
            transport: Self.transport(
                #"{"error":"ResourceNotFound","detail":"License key not found."}"#, status: 404))
        #expect(
            await own404.validate(licenseKey: "K", instanceID: "i-1")
                == .rejected(reason: "License key not found."))
        for body in [
            #"{"detail":"Not Found"}"#,
            #"{"error":"NotFound","detail":"Unknown API version."}"#
        ] {
            let other404 = PolarValidator(
                organizationID: Self.testOrgID,
                expectedBenefitID: Self.testBenefitID,
                transport: Self.transport(body, status: 404))
            guard
                case .unreachable = await other404.validate(
                    licenseKey: "K", instanceID: "i-1")
            else {
                Issue.record("a 404 that is not ResourceNotFound must preserve grace: \(body)")
                return
            }
        }
    }

    @Test("Validate revokes on a 403 denial; 422/400 and bodyless 404 preserve grace")
    func denialBodiesOn4xxAreAuthoritative() async {
        for body in [
            #"{"error":"NotPermitted","detail":"License key is disabled."}"#,
            #"{"detail":[{"msg":"License key is disabled."}]}"#
        ] {
            let denied = PolarValidator(
                organizationID: Self.testOrgID,
                expectedBenefitID: Self.testBenefitID,
                transport: Self.transport(body, status: 403))
            #expect(
                await denied.validate(licenseKey: "K", instanceID: "i-1")
                    == .rejected(reason: "License key is disabled."))
            for status in [400, 422] {
                let validator = PolarValidator(
                    organizationID: Self.testOrgID,
                    expectedBenefitID: Self.testBenefitID,
                    transport: Self.transport(body, status: status))
                guard
                    case .unreachable = await validator.validate(
                        licenseKey: "K", instanceID: "i-1")
                else {
                    Issue.record("HTTP \(status) on validate must preserve grace")
                    return
                }
            }
        }
        let deactivateEmpty404 = PolarValidator(
            organizationID: Self.testOrgID,
            expectedBenefitID: Self.testBenefitID,
            transport: Self.transport("", status: 404))
        guard
            case .unreachable = await deactivateEmpty404.deactivate(
                licenseKey: "K", instanceID: "i-1")
        else {
            Issue.record("bodyless 404 on deactivate must be unreachable, not authoritative")
            return
        }
        let deactivateStructured404 = PolarValidator(
            organizationID: Self.testOrgID,
            expectedBenefitID: Self.testBenefitID,
            transport: Self.transport(
                #"{"error":"ResourceNotFound","detail":"Activation not found"}"#, status: 404))
        #expect(
            await deactivateStructured404.deactivate(licenseKey: "K", instanceID: "i-1")
                == .rejected(reason: "Activation not found"))
    }

    @Test(
        "UUID pin comparisons are case-insensitive and foreign 2xx activations release their slot")
    func uuidCaseAndForeignSlotCleanup() async {
        let upperValidator = PolarValidator(
            organizationID: Self.testOrgID.uppercased(),
            expectedBenefitID: Self.testBenefitID.uppercased(),
            transport: Self.transport(Self.activatedJSON))
        #expect(
            await upperValidator.activate(licenseKey: "K-1", instanceName: "Mac")
                == .confirmed(instanceID: "inst-42", updatesUntil: .set(nil)))

        final class Box: @unchecked Sendable { var paths: [String] = [] }
        let box = Box()
        let foreignJSON = """
            {"id":"leaked-inst-9","license_key_id":"lk-other",
             "license_key":{"id":"lk-other","organization_id":"\(Self.testOrgID)",
             "benefit_id":"sibling-product-benefit","status":"granted","expires_at":null}}
            """
        let cleanupValidator = PolarValidator(
            organizationID: Self.testOrgID,
            expectedBenefitID: Self.testBenefitID,
            transport: { request in
                let path = request.url?.lastPathComponent ?? ""
                box.paths.append(path)
                let status = path == "deactivate" ? 204 : 200
                let body = path == "deactivate" ? "" : foreignJSON
                return (
                    Data(body.utf8),
                    HTTPURLResponse(
                        url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
                )
            })
        let result = await cleanupValidator.activate(licenseKey: "K-SIBLING", instanceName: "Mac")
        guard case .rejected = result else {
            Issue.record("foreign benefit_id must be rejected")
            return
        }
        #expect(box.paths == ["activate", "deactivate"])
    }

    @Test(
        "An activation Gancho cannot read is unreachable and releases its slot",
        arguments: [
            #""license_key_id":"lk-42""#,
            """
            "license_key":{"organization_id":"\(testOrgID)","benefit_id":"\(testBenefitID)",
             "status":"granted","expires_at":"corrupted-date"}
            """,
            #""license_key":{"status":"granted","expires_at":1767000000}"#
        ])
    func unreadableActivationReleasesItsSlot(fields: String) async {
        final class Box: @unchecked Sendable { var paths: [String] = [] }
        let box = Box()
        let validator = PolarValidator(
            organizationID: Self.testOrgID,
            expectedBenefitID: Self.testBenefitID,
            transport: { request in
                let path = request.url?.lastPathComponent ?? ""
                box.paths.append(path)
                let status = path == "deactivate" ? 204 : 200
                let body = path == "deactivate" ? "" : #"{"id":"inst-42",\#(fields)}"#
                return (
                    Data(body.utf8),
                    HTTPURLResponse(
                        url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
                )
            })
        guard case .unreachable = await validator.activate(licenseKey: "K", instanceName: "Mac")
        else {
            Issue.record("an unreadable activation must be unreachable")
            return
        }
        #expect(box.paths == ["activate", "deactivate"])
    }

    @Test("Non-Polar 404 on activate or deactivate is unreachable instead of definitive")
    func nonPolar404IsUnreachableOnActivateAndDeactivate() async {
        let generic404 = #"{"detail":"Not Found"}"#
        let validator = PolarValidator(
            organizationID: Self.testOrgID,
            expectedBenefitID: Self.testBenefitID,
            transport: Self.transport(generic404, status: 404))
        guard case .unreachable = await validator.activate(licenseKey: "K", instanceName: "Mac")
        else {
            Issue.record("non-Polar 404 on activate must be unreachable, not invalid key")
            return
        }
        guard
            case .unreachable = await validator.deactivate(licenseKey: "K", instanceID: "inst-1")
        else {
            Issue.record("non-Polar 404 on deactivate must be unreachable, not confirmed")
            return
        }

        let polar404 = #"{"error":"ResourceNotFound","detail":"Activation not found"}"#
        let polarValidator = PolarValidator(
            organizationID: Self.testOrgID,
            expectedBenefitID: Self.testBenefitID,
            transport: Self.transport(polar404, status: 404))
        guard
            case .rejected = await polarValidator.deactivate(licenseKey: "K", instanceID: "inst-1")
        else {
            Issue.record("Polar ResourceNotFound 404 on deactivate should stay rejected")
            return
        }
    }
}

@Suite("License entitlement policy")
struct LicenseEntitlementPolicyTests {
    private func record(validatedAt: TimeInterval) -> LicenseActivationRecord {
        LicenseActivationRecord(
            licenseKey: "K", instanceID: "i-1",
            activatedAt: Date(timeIntervalSince1970: 0),
            lastValidatedAt: Date(timeIntervalSince1970: validatedAt))
    }

    @Test("No activation means no entitlement")
    func noRecord() {
        #expect(
            LicenseEntitlementPolicy.entitlement(for: nil, now: Date()) == .none)
    }

    @Test("A recently confirmed license is Pro")
    func confirmedIsPro() {
        #expect(
            LicenseEntitlementPolicy.entitlement(
                for: record(validatedAt: 0), now: Date(timeIntervalSince1970: 60)) == .pro)
    }

    @Test("Pro survives an offline stretch right up to the edge of grace")
    func graceHoldsThenLapses() {
        let grace = LicenseEntitlementPolicy.offlineGrace
        let stored = record(validatedAt: 0)
        #expect(
            LicenseEntitlementPolicy.entitlement(
                for: stored, now: Date(timeIntervalSince1970: grace)) == .pro)
        #expect(
            LicenseEntitlementPolicy.entitlement(
                for: stored, now: Date(timeIntervalSince1970: grace + 1)) == .lapsed)
    }

    @Test("Lapsed is not the same as never activated")
    func lapsedIsDistinct() {
        let lapsed = LicenseEntitlementPolicy.entitlement(
            for: record(validatedAt: 0),
            now: Date(timeIntervalSince1970: LicenseEntitlementPolicy.offlineGrace * 2))
        #expect(lapsed == .lapsed)
        #expect(lapsed != .none)
    }

    @Test("A backwards clock keeps Pro but is due for revalidation immediately")
    func backwardsClockIsSafe() {
        let stored = record(validatedAt: 10_000)
        let past = Date(timeIntervalSince1970: 0)
        #expect(LicenseEntitlementPolicy.entitlement(for: stored, now: past) == .pro)
        #expect(LicenseEntitlementPolicy.needsRevalidation(stored, now: past))
    }

    @Test("Revalidation is due only once the interval has elapsed")
    func revalidationSchedule() {
        let interval = LicenseEntitlementPolicy.revalidationInterval
        let stored = record(validatedAt: 0)
        #expect(
            !LicenseEntitlementPolicy.needsRevalidation(
                stored, now: Date(timeIntervalSince1970: interval - 1)))
        #expect(
            LicenseEntitlementPolicy.needsRevalidation(
                stored, now: Date(timeIntervalSince1970: interval)))
    }
}
