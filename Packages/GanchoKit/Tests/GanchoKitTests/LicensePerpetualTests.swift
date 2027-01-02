import Foundation
import Testing

@testable import GanchoKit

@MainActor
@Suite("Perpetual Pro license")
struct LicensePerpetualTests {
    nonisolated private static let orgID = "org-gancho-test-uuid"
    nonisolated private static let benefitID = "benefit-gancho-pro-uuid"
    nonisolated private static let validatedAt = Date(timeIntervalSince1970: 1_767_225_600)
    /// The record as v0.16.0 stores it, validated at `validatedAt`.
    nonisolated private static let storedRecord =
        #"{"activatedAt":"2026-01-01T00:00:00Z","instanceID":"i-1","instanceName":"Mac","#
        + #""lastValidatedAt":"2026-01-01T00:00:00Z","licenseKey":"K-1","provider":"polar"}"#

    struct Reply: Sendable {
        let status: Int
        let body: String

        static func key(status: String, expiresAt: String) -> Reply {
            Reply(
                status: 200,
                body: #"{"id":"lk-1","organization_id":"\#(orgID)","benefit_id":"\#(benefitID)","#
                    + #""status":"\#(status)","expires_at":\#(expiresAt)}"#)
        }

        static func notFound(_ detail: String) -> Reply {
            Reply(status: 404, body: #"{"error":"ResourceNotFound","detail":"\#(detail)"}"#)
        }
    }

    private static func handler(
        store: InMemoryLicenseTokenStore, reply: Reply, daysLater: Double,
        configured: Bool = true
    ) -> LicenseKeyPurchaseHandler {
        let now = validatedAt.addingTimeInterval(daysLater * 24 * 60 * 60)
        return LicenseKeyPurchaseHandler(
            store: store,
            authority: PolarValidator(
                organizationID: configured ? orgID : nil,
                expectedBenefitID: configured ? benefitID : nil,
                transport: { request in
                    let response = HTTPURLResponse(
                        url: request.url!, statusCode: reply.status, httpVersion: nil,
                        headerFields: nil)!
                    return (Data(reply.body.utf8), response)
                }),
            instanceName: "Mac",
            now: { now })
    }

    @Test(
        "A granted key keeps Pro past its expiry date, and the check renews the grace period",
        arguments: [
            Reply.key(status: "granted", expiresAt: #""2026-02-01T00:00:00.000000Z""#),
            Reply.key(status: "granted", expiresAt: #""not-a-date""#),
            Reply.notFound("License key has expired.")
        ])
    func expiryDateKeepsPro(reply: Reply) async throws {
        let store = InMemoryLicenseTokenStore(token: Self.storedRecord)
        let handler = Self.handler(store: store, reply: reply, daysLater: 400)

        #expect(handler.entitlement == .lapsed)
        #expect(await handler.refreshIfNeeded() == .pro)
        let saved = try JSONDecoder.license.decode(
            LicenseActivationRecord.self, from: Data(try #require(store.load()).utf8))
        #expect(saved.lastValidatedAt == Self.validatedAt.addingTimeInterval(400 * 24 * 60 * 60))
    }

    @Test(
        "A refunded or revoked key drops Pro even when it also carries a past date",
        arguments: [
            Reply.key(status: "revoked", expiresAt: #""2026-02-01T00:00:00Z""#),
            Reply.key(status: "disabled", expiresAt: #""2026-02-01T00:00:00Z""#),
            Reply.notFound("License key is no longer active."),
            Reply.notFound("Not found")
        ])
    func revocationStillDropsPro(reply: Reply) async {
        let store = InMemoryLicenseTokenStore(token: Self.storedRecord)
        let handler = Self.handler(store: store, reply: reply, daysLater: 8)

        #expect(await handler.refreshIfNeeded() == .free)
        #expect(store.load() == nil)
    }

    @Test(
        "An answer that did not come from Polar keeps Pro and the stored license",
        arguments: [
            Reply(status: 403, body: #"{"error":"Access denied by network policy"}"#),
            Reply(status: 403, body: #"{"error":"NotPermitted","detail":"Blocked"}"#),
            Reply(status: 404, body: #"{"error":"NotFound","detail":"No such route"}"#),
            Reply(status: 200, body: #"{"error":"Sign in to this network"}"#)
        ])
    func answerFromAProxyChangesNothing(reply: Reply) async {
        let store = InMemoryLicenseTokenStore(token: Self.storedRecord)
        let handler = Self.handler(store: store, reply: reply, daysLater: 8)

        #expect(await handler.refreshIfNeeded() == .pro)
        #expect(await handler.recheckNow() == .pro)
        #expect(store.load() == Self.storedRecord)
    }

    @Test("Activating a granted key with a past date unlocks Pro")
    func activationIgnoresThePastDate() async {
        let key = Reply.key(status: "granted", expiresAt: #""2020-01-01T00:00:00Z""#)
        let handler = Self.handler(
            store: InMemoryLicenseTokenStore(),
            reply: Reply(status: 200, body: #"{"id":"i-2","license_key":\#(key.body)}"#),
            daysLater: 0)

        #expect(await handler.activateResult(licenseKey: "K-2") == .activated)
        #expect(await handler.currentTier() == .pro)
    }

    @Test("A build without Polar identifiers keeps a stored license and never grants one")
    func unconfiguredBuildKeepsOnlyAStoredLicense() async {
        let refusal = Reply.notFound("License key is no longer active.")
        let owner = Self.handler(
            store: InMemoryLicenseTokenStore(token: Self.storedRecord), reply: refusal,
            daysLater: 400, configured: false)
        #expect(owner.holdsUnverifiableLicense)
        #expect(await owner.refreshIfNeeded() == .pro)
        #expect(await owner.recheckNow() == .pro)

        let free = Self.handler(
            store: InMemoryLicenseTokenStore(), reply: refusal, daysLater: 400, configured: false)
        #expect(!free.holdsUnverifiableLicense)
        #expect(await free.activateResult(licenseKey: "K-1") == .notLicensable)
        #expect(await free.refreshIfNeeded() == .free)

        let configured = Self.handler(
            store: InMemoryLicenseTokenStore(token: Self.storedRecord), reply: refusal,
            daysLater: 31)
        #expect(!configured.holdsUnverifiableLicense)
        #expect(configured.entitlement == .lapsed)
    }
}
