import CryptoKit
import Foundation
import Testing

@testable import GanchoKit

@Suite("OfflineSignedLicenseVerifier — Ed25519 offline license verification")
struct OfflineSignedLicenseTokenTests {
    private func sign(
        _ payload: OfflineLicensePayload, with privateKey: Curve25519.Signing.PrivateKey
    ) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let payloadData = try encoder.encode(payload)
        var message = OfflineSignedLicenseVerifier.signingDomainPrefix
        message.append(payloadData)
        let signature = try privateKey.signature(for: message)
        return
            "\(OfflineSignedLicenseVerifier.tokenPrefix)."
            + "\(OfflineSignedLicenseVerifier.encodeBase64URL(payloadData))."
            + "\(OfflineSignedLicenseVerifier.encodeBase64URL(signature))"
    }

    @Test(
        "Verifies valid Ed25519 token and integrates with LicenseEntitlementPolicy without online refresh"
    )
    func verifiesValidTokenAndPolicyIntegration() throws {
        let signingKey = Curve25519.Signing.PrivateKey()
        let verifier = try OfflineSignedLicenseVerifier(
            publicKeyBase64: signingKey.publicKey.rawRepresentation.base64EncodedString())
        let issued = Date(timeIntervalSince1970: 1_760_000_000)
        let expires = issued.addingTimeInterval(365 * 24 * 60 * 60)
        let payload = OfflineLicensePayload(
            licenseID: "lic-1001",
            instanceID: "inst-abc",
            plan: "pro",
            issuedAt: issued,
            expiresAt: expires,
            provider: .offlineSigned)

        let token = try sign(payload, with: signingKey)
        let result = verifier.verify(token, now: issued.addingTimeInterval(60))
        #expect(result == .valid(payload))

        let record = OfflineSignedLicenseVerifier.activationRecord(
            from: payload, instanceName: "Gancho Mac · 4D2K", validatedAt: issued)
        #expect(record.provider == .offlineSigned)
        #expect(record.expiresAt == expires)
        #expect(
            LicenseEntitlementPolicy.entitlement(
                for: record, now: issued.addingTimeInterval(180 * 24 * 60 * 60),
                activeProvider: .polar) == .pro)
        #expect(
            LicenseEntitlementPolicy.entitlement(
                for: record, now: expires, activeProvider: .polar) == .lapsed)
        #expect(
            !LicenseEntitlementPolicy.needsRevalidation(
                record, now: issued.addingTimeInterval(90 * 24 * 60 * 60),
                activeProvider: .polar))
        #expect(!LicenseEntitlementPolicy.needsMigration(record, activeProvider: .polar))
    }

    @Test(
        "Rejects tampered payload, wrong key, wrong plan, inverted expiry, and non-canonical base64"
    )
    func rejectsTamperedExpiredAndMalformedTokens() throws {
        let signingKey = Curve25519.Signing.PrivateKey()
        let otherKey = Curve25519.Signing.PrivateKey()
        let verifier = OfflineSignedLicenseVerifier(publicKey: signingKey.publicKey)
        let otherVerifier = OfflineSignedLicenseVerifier(publicKey: otherKey.publicKey)

        let issued = Date(timeIntervalSince1970: 1_760_000_000)
        let expires = issued.addingTimeInterval(3600)
        let payload = OfflineLicensePayload(
            licenseID: "lic-2002",
            instanceID: "inst-xyz",
            plan: "pro",
            issuedAt: issued,
            expiresAt: expires)
        let token = try sign(payload, with: signingKey)

        #expect(otherVerifier.verify(token, now: issued) == .invalidSignature)

        let parts = token.split(separator: ".")
        let tamperedPayload = OfflineSignedLicenseVerifier.encodeBase64URL(
            Data(#"{"licenseID":"hacked","instanceID":"inst-xyz","plan":"pro"}"#.utf8))
        let tamperedToken = "\(parts[0]).\(tamperedPayload).\(parts[2])"
        #expect(verifier.verify(tamperedToken, now: issued) == .invalidSignature)

        // Exact expiry timestamp is expired.
        #expect(verifier.verify(token, now: expires) == .expired(payload))

        // Wrong plan and blank claims are malformed even when validly signed.
        let freePlan = try sign(
            OfflineLicensePayload(
                licenseID: "lic-free", instanceID: "inst-1", plan: "free", issuedAt: issued),
            with: signingKey)
        #expect(verifier.verify(freePlan, now: issued) == .malformed)

        let blankID = try sign(
            OfflineLicensePayload(
                licenseID: "   ", instanceID: "inst-1", plan: "pro", issuedAt: issued),
            with: signingKey)
        #expect(verifier.verify(blankID, now: issued) == .malformed)

        let invertedExpiry = try sign(
            OfflineLicensePayload(
                licenseID: "lic-inv", instanceID: "inst-1", plan: "pro",
                issuedAt: issued, expiresAt: issued),
            with: signingKey)
        #expect(verifier.verify(invertedExpiry, now: issued.addingTimeInterval(-10)) == .malformed)

        // Non-canonical standard Base64 padding '=' must fail as malformed.
        #expect(OfflineSignedLicenseVerifier.decodeBase64URL("YWJj=") == nil)
        #expect(OfflineSignedLicenseVerifier.decodeBase64URL("ab+cd/ef") == nil)
        #expect(verifier.verify("not-a-token", now: issued) == .malformed)
        #expect(verifier.verify("gancho2.abc.def", now: issued) == .malformed)
    }
}
