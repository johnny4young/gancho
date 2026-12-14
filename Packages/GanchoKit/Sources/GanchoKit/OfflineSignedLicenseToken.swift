import CryptoKit
import Foundation

/// Claims carried inside an offline Ed25519-signed license token issued by a
/// minimal server-side signer. The app ships ONLY the verification public key,
/// never a signing secret.
public struct OfflineLicensePayload: Codable, Equatable, Sendable {
    public let licenseID: String
    public let instanceID: String
    public let plan: String
    public let issuedAt: Date
    public let expiresAt: Date?
    public let provider: LicenseProvider

    public init(
        licenseID: String,
        instanceID: String,
        plan: String,
        issuedAt: Date,
        expiresAt: Date? = nil,
        provider: LicenseProvider = .offlineSigned
    ) {
        self.licenseID = licenseID
        self.instanceID = instanceID
        self.plan = plan
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.provider = provider
    }
}

/// Verifies compact offline Ed25519 license tokens (`gancho1.<payload>.<sig>`).
/// Signature verification runs over the exact raw payload bytes with domain
/// separation BEFORE JSON decoding so untrusted tokens fail closed.
public struct OfflineSignedLicenseVerifier: Sendable {
    public enum VerificationResult: Equatable, Sendable {
        case valid(OfflineLicensePayload)
        case expired(OfflineLicensePayload)
        case invalidSignature
        case malformed
    }

    public static let tokenPrefix = "gancho1"
    public static let defaultExpectedPlan = "pro"
    public static let signingDomainPrefix = Data("gancho-license-v1:".utf8)

    private let publicKey: Curve25519.Signing.PublicKey
    private let expectedPlan: String

    public init(
        publicKey: Curve25519.Signing.PublicKey,
        expectedPlan: String = OfflineSignedLicenseVerifier.defaultExpectedPlan
    ) {
        self.publicKey = publicKey
        self.expectedPlan = expectedPlan
    }

    public init(
        publicKeyBase64: String,
        expectedPlan: String = OfflineSignedLicenseVerifier.defaultExpectedPlan
    ) throws {
        guard let raw = Data(base64Encoded: publicKeyBase64) else {
            throw CryptoKitError.incorrectKeySize
        }
        self.publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: raw)
        self.expectedPlan = expectedPlan
    }

    /// Verifies a signed token string (`gancho1.<base64url-json>.<base64url-ed25519-sig>`).
    public func verify(_ token: String, now: Date = Date()) -> VerificationResult {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == Self.tokenPrefix,
            let payloadData = Self.decodeBase64URL(String(parts[1])),
            let signatureData = Self.decodeBase64URL(String(parts[2]))
        else {
            return .malformed
        }

        var signedMessage = Self.signingDomainPrefix
        signedMessage.append(payloadData)
        guard publicKey.isValidSignature(signatureData, for: signedMessage) else {
            return .invalidSignature
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payload = try? decoder.decode(OfflineLicensePayload.self, from: payloadData),
            !payload.licenseID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !payload.instanceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            payload.plan.trimmingCharacters(in: .whitespacesAndNewlines) == expectedPlan
        else {
            return .malformed
        }
        if let expiresAt = payload.expiresAt {
            guard expiresAt > payload.issuedAt else { return .malformed }
            if now >= expiresAt {
                return .expired(payload)
            }
        }
        return .valid(payload)
    }

    /// Converts a verified offline payload into a ``LicenseActivationRecord``
    /// tagged as `.offlineSigned` so ``LicenseEntitlementPolicy`` enforces
    /// `expiresAt` offline and never sends the token to an online endpoint.
    public static func activationRecord(
        from payload: OfflineLicensePayload,
        instanceName: String? = nil,
        validatedAt: Date = Date()
    ) -> LicenseActivationRecord {
        LicenseActivationRecord(
            licenseKey: payload.licenseID,
            instanceID: payload.instanceID,
            activatedAt: payload.issuedAt,
            lastValidatedAt: validatedAt,
            provider: .offlineSigned,
            instanceName: instanceName,
            expiresAt: payload.expiresAt)
    }

    static func encodeBase64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decodeBase64URL(_ encoded: String) -> Data? {
        guard !encoded.isEmpty,
            encoded.utf8.allSatisfy({ byte in
                (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
                    || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
                    || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                    || byte == UInt8(ascii: "-")
                    || byte == UInt8(ascii: "_")
            })
        else { return nil }
        var base64 =
            encoded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 {
            base64.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: base64)
    }
}
