import Foundation

/// Outcome returned by any direct-download licensing authority.
public enum LicenseAuthorityResult: Sendable, Equatable {
    case confirmed(instanceID: String)
    case rejected(reason: String)
    case unreachable(reason: String)
}

/// Abstracts the external licensing provider so switching providers never
/// rewrites local entitlement, grace, or migration policy.
public protocol LicenseAuthority: Sendable {
    var provider: LicenseProvider { get }
    /// Whether this build carries the configuration required to activate new keys.
    var isConfiguredForActivation: Bool { get }
    func activate(licenseKey: String, instanceName: String) async -> LicenseAuthorityResult
    func validate(licenseKey: String, instanceID: String) async -> LicenseAuthorityResult
    func deactivate(licenseKey: String, instanceID: String) async -> LicenseAuthorityResult
}

extension LicenseAuthority {
    public var isConfiguredForActivation: Bool { true }
}

/// Build-time Polar Customer Portal identifiers injected into `Info.plist`.
/// Empty or unexpanded values stay `nil` so unconfigured builds fail closed.
public enum PolarConfiguration: Sendable {
    public static let organizationIDInfoPlistKey = "GanchoPolarOrganizationID"
    public static let benefitIDInfoPlistKey = "GanchoPolarBenefitID"
    public static let checkoutURLInfoPlistKey = "GanchoPolarCheckoutURL"

    public static var organizationID: String? {
        normalizedValue(
            Bundle.main.object(forInfoDictionaryKey: organizationIDInfoPlistKey) as? String)
    }

    public static var benefitID: String? {
        normalizedValue(
            Bundle.main.object(forInfoDictionaryKey: benefitIDInfoPlistKey) as? String)
    }

    public static func normalizedValue(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty,
            !trimmed.hasPrefix("$("),
            !trimmed.hasPrefix("${")
        else { return nil }
        return trimmed
    }
}

/// Talks to the Polar Customer Portal License Keys API for direct-download
/// activation, periodic revalidation, and slot release via an injected `Transport`
/// so GanchoKit stays pure and no clipboard content ever leaves the device.
public struct PolarValidator: LicenseAuthority, Sendable {
    public typealias Result = LicenseAuthorityResult

    public var provider: LicenseProvider { .polar }

    public var isConfiguredForActivation: Bool {
        organizationID != nil && expectedBenefitID != nil
    }

    /// Performs the HTTP round-trip. The app passes a URLSession-backed closure;
    /// tests pass a canned one.
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private let endpoint: URL
    private let organizationID: String?
    private let expectedBenefitID: String?
    private let transport: Transport
    private let now: @Sendable () -> Date

    public init(
        endpoint: URL = URL(string: "https://api.polar.sh/v1/customer-portal/license-keys")!,
        organizationID: String? = PolarConfiguration.organizationID,
        expectedBenefitID: String? = PolarConfiguration.benefitID,
        transport: @escaping Transport,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.endpoint = endpoint
        self.organizationID = PolarConfiguration.normalizedValue(organizationID)
        self.expectedBenefitID = PolarConfiguration.normalizedValue(expectedBenefitID)
        self.transport = transport
        self.now = now
    }

    public func activate(licenseKey: String, instanceName: String) async -> Result {
        guard let orgID = organizationID, let benefitID = expectedBenefitID else {
            return .rejected(reason: Self.notConfiguredReason)
        }
        let body = ActivateRequest(key: licenseKey, organizationId: orgID, label: instanceName)
        return await postJSON(operation: .activate, body: body, licenseKeyForCleanup: licenseKey) {
            status, data in
            Self.parseActivation(
                status: status, data: data,
                expectedOrgID: orgID, expectedBenefitID: benefitID, now: now())
        }
    }

    /// Re-confirms a license Gancho already activated. Polar reports a
    /// refunded, expired, revoked, or disabled license here, which is how
    /// revocation reaches an install that is already running.
    public func validate(licenseKey: String, instanceID: String) async -> Result {
        guard let orgID = organizationID, let benefitID = expectedBenefitID else {
            return .unreachable(reason: Self.notConfiguredReason)
        }
        let body = ValidateRequest(key: licenseKey, organizationId: orgID, activationId: instanceID)
        return await postJSON(operation: .validate, body: body) { status, data in
            Self.parseValidation(
                status: status, data: data, instanceID: instanceID,
                expectedOrgID: orgID, expectedBenefitID: benefitID, now: now())
        }
    }

    /// Releases this install's activation slot so the license can be moved to
    /// another Mac. Polar returns `204 No Content` on success and `404` when
    /// the activation is already absent.
    public func deactivate(licenseKey: String, instanceID: String) async -> Result {
        guard let orgID = organizationID else {
            return .unreachable(reason: Self.notConfiguredReason)
        }
        let body = ValidateRequest(key: licenseKey, organizationId: orgID, activationId: instanceID)
        return await postJSON(operation: .deactivate, body: body) { status, data in
            Self.parseDeactivation(status: status, data: data, instanceID: instanceID)
        }
    }

    private enum Verdict {
        case confirmed(String)
        case denied(String?, releaseInstanceID: String? = nil)
        case unrecognized(releaseInstanceID: String? = nil)
    }

    private enum Operation: String {
        case activate
        case validate
        case deactivate
    }

    private enum Identity {
        case trusted
        case foreign
        case absent
    }

    private static let foreignKeyReason = "That license key is not a Gancho Pro license"
    private static let notConfiguredReason = "This build is not configured for license activation"
    private static let serviceUnavailableReason = "Polar is temporarily unavailable"

    private static func uuidEquals(_ lhs: String, _ rhs: String) -> Bool {
        lhs.caseInsensitiveCompare(rhs) == .orderedSame
    }

    private static func identity(
        orgID: String?, benefitID: String?, expectedOrgID: String, expectedBenefitID: String
    ) -> Identity {
        guard let orgID, !orgID.isEmpty, let benefitID, !benefitID.isEmpty else {
            return .absent
        }
        return uuidEquals(orgID, expectedOrgID) && uuidEquals(benefitID, expectedBenefitID)
            ? .trusted : .foreign
    }

    private enum ExpiryState {
        case valid
        case expired
        case unparseable
    }

    private static func checkExpiry(_ raw: String?, now: Date) -> ExpiryState {
        guard let raw, !raw.isEmpty else { return .valid }
        guard let expiryDate = parseISO8601(raw) else { return .unparseable }
        return expiryDate <= now ? .expired : .valid
    }

    private static func checkKeyStatus(
        _ status: String?, expiresAt: String?, now: Date, releaseInstanceID: String? = nil
    ) -> Verdict? {
        guard let status else { return .unrecognized(releaseInstanceID: releaseInstanceID) }
        if status == "revoked" || status == "disabled" {
            return .denied("License key is not active", releaseInstanceID: releaseInstanceID)
        }
        guard status == "granted" else {
            return .unrecognized(releaseInstanceID: releaseInstanceID)
        }
        switch checkExpiry(expiresAt, now: now) {
        case .valid: return nil
        case .expired:
            return .denied("License key has expired", releaseInstanceID: releaseInstanceID)
        case .unparseable: return .unrecognized(releaseInstanceID: releaseInstanceID)
        }
    }

    private static func parseActivation(
        status: Int?, data: Data,
        expectedOrgID: String, expectedBenefitID: String, now: Date
    ) -> Verdict {
        if let status, !(200...299).contains(status) {
            // A proxy or an unknown route answers 404 without Polar's error code.
            guard [400, 403, 422].contains(status) || (status == 404 && errorCode(in: data) != nil)
            else { return .unrecognized() }
            return parseClientError(data: data)
        }
        // Read alone, so an answer with an unexpected field still releases its slot.
        let id = (try? makeDecoder().decode(ActivationID.self, from: data))
            .map { $0.id.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
        guard let payload = try? Self.makeDecoder().decode(ActivateResponse.self, from: data) else {
            return .unrecognized(releaseInstanceID: id)
        }
        guard let id else {
            return payload.errorMessage.map { .denied($0) } ?? .unrecognized()
        }
        guard let keyObj = payload.licenseKey else {
            return payload.errorMessage.map { .denied($0, releaseInstanceID: id) }
                ?? .unrecognized(releaseInstanceID: id)
        }
        if let outerKeyID = payload.licenseKeyId, let innerKeyID = keyObj.id,
            !uuidEquals(outerKeyID, innerKeyID)
        {
            return .denied(Self.foreignKeyReason, releaseInstanceID: id)
        }
        if let failure = checkKeyStatus(
            keyObj.status, expiresAt: keyObj.expiresAt, now: now, releaseInstanceID: id)
        {
            return failure
        }
        // Activation grants a new entitlement, so missing or mismatched pins fail closed.
        let match = identity(
            orgID: keyObj.organizationId, benefitID: keyObj.benefitId,
            expectedOrgID: expectedOrgID, expectedBenefitID: expectedBenefitID)
        return match == .trusted
            ? .confirmed(id)
            : .denied(Self.foreignKeyReason, releaseInstanceID: id)
    }

    private static func parseValidation(
        status: Int?, data: Data, instanceID: String,
        expectedOrgID: String, expectedBenefitID: String, now: Date
    ) -> Verdict {
        if let status, !(200...299).contains(status) {
            // Only a 403 or Polar's own ResourceNotFound is a revocation. An unknown route, a proxy
            // or a retired API version can also answer 404, and must preserve grace.
            guard status == 403 || (status == 404 && isResourceNotFound(data)) else {
                return .unrecognized()
            }
            return parseClientError(data: data)
        }
        guard let payload = try? Self.makeDecoder().decode(ValidateResponse.self, from: data) else {
            return .unrecognized()
        }
        if let errorMessage = payload.errorMessage, payload.status == nil {
            return .denied(errorMessage)
        }
        if let failure = checkKeyStatus(payload.status, expiresAt: payload.expiresAt, now: now) {
            return failure
        }
        // Revalidation protects an existing entitlement: foreign pins revoke,
        // while missing pins preserve offline grace against response-shape drift.
        switch identity(
            orgID: payload.organizationId, benefitID: payload.benefitId,
            expectedOrgID: expectedOrgID, expectedBenefitID: expectedBenefitID)
        {
        case .trusted: return .confirmed(instanceID)
        case .foreign: return .denied(Self.foreignKeyReason)
        case .absent: return .unrecognized()
        }
    }

    private static func parseDeactivation(
        status: Int?, data: Data, instanceID: String
    ) -> Verdict {
        if status == 204 || (status != nil && (200...299).contains(status!)) {
            return .confirmed(instanceID)
        }
        if let status, !(200...299).contains(status) {
            guard status == 404 && isResourceNotFound(data) else { return .unrecognized() }
            return parseClientError(data: data)
        }
        return data.isEmpty ? .confirmed(instanceID) : .unrecognized()
    }

    /// Polar's own answer for a missing, revoked, or expired key.
    private static func isResourceNotFound(_ data: Data) -> Bool {
        errorCode(in: data) == "ResourceNotFound"
    }

    private static func errorCode(in data: Data) -> String? {
        (try? makeDecoder().decode(ErrorEnvelope.self, from: data))?.error
    }

    private static func parseClientError(data: Data) -> Verdict {
        if let message = extractErrorMessage(from: data) {
            return .denied(message)
        }
        return .unrecognized()
    }

    private func postJSON<Body: Encodable>(
        operation: Operation,
        body: Body,
        licenseKeyForCleanup: String? = nil,
        verdict: (Int?, Data) -> Verdict
    ) async -> Result {
        var request = URLRequest(url: endpoint.appendingPathComponent(operation.rawValue))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.keyEncodingStrategy = .convertToSnakeCase
        guard let encodedBody = try? encoder.encode(body) else {
            return .unreachable(reason: Self.serviceUnavailableReason)
        }
        request.httpBody = encodedBody

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport(request)
        } catch {
            return .unreachable(reason: Self.serviceUnavailableReason)
        }

        let status = (response as? HTTPURLResponse)?.statusCode
        if let status,
            status >= 500 || status == 429 || status == 410 || status == 408 || status == 401
                || status == 407 || (status < 400 && !(200...299).contains(status))
        {
            return .unreachable(reason: Self.serviceUnavailableReason)
        }

        switch verdict(status, data) {
        case .confirmed(let id): return .confirmed(instanceID: id)
        case .denied(let reason, let leakedInstanceID):
            if let key = licenseKeyForCleanup, let leakedInstanceID {
                _ = await deactivate(licenseKey: key, instanceID: leakedInstanceID)
            }
            return .rejected(reason: reason ?? "License key is not active")
        case .unrecognized(let leakedInstanceID):
            if let key = licenseKeyForCleanup, let leakedInstanceID {
                _ = await deactivate(licenseKey: key, instanceID: leakedInstanceID)
            }
            return .unreachable(reason: "Unexpected Polar response")
        }
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }

    private static func parseISO8601(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        let basic = ISO8601DateFormatter()
        basic.formatOptions = [.withInternetDateTime]
        return basic.date(from: raw)
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        guard !data.isEmpty,
            let decoded = try? makeDecoder().decode(ErrorEnvelope.self, from: data)
        else { return nil }
        return decoded.message
    }

    private struct ActivateRequest: Encodable {
        let key: String
        let organizationId: String
        let label: String
    }

    private struct ValidateRequest: Encodable {
        let key: String
        let organizationId: String
        let activationId: String
    }

    private struct ActivationID: Decodable {
        let id: String
    }

    private struct ActivateResponse: Decodable {
        let licenseKeyId: String?
        let licenseKey: LicenseKeyObject?
        let error: String?
        let detail: ErrorDetail?

        var errorMessage: String? { ErrorEnvelope.resolve(error: error, detail: detail) }
    }

    private struct LicenseKeyObject: Decodable {
        let id: String?
        let organizationId: String?
        let benefitId: String?
        let status: String?
        let expiresAt: String?
    }

    private struct ValidateResponse: Decodable {
        let id: String?
        let organizationId: String?
        let benefitId: String?
        let status: String?
        let expiresAt: String?
        let error: String?
        let detail: ErrorDetail?

        var errorMessage: String? { ErrorEnvelope.resolve(error: error, detail: detail) }
    }

    private struct ErrorEnvelope: Decodable {
        let error: String?
        let detail: ErrorDetail?

        var message: String? { Self.resolve(error: error, detail: detail) }

        static func resolve(error: String?, detail: ErrorDetail?) -> String? {
            if let text = detail?.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                !text.isEmpty
            {
                return text
            }
            if let text = error?.trimmingCharacters(in: .whitespacesAndNewlines),
                !text.isEmpty
            {
                return text
            }
            return nil
        }
    }

    private enum ErrorDetail: Decodable {
        case string(String)
        case items([ErrorDetailItem])

        var text: String? {
            switch self {
            case .string(let value): value
            case .items(let items):
                items.compactMap(\.msg).joined(separator: "; ")
            }
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let value = try? container.decode(String.self) {
                self = .string(value)
            } else if let items = try? container.decode([ErrorDetailItem].self) {
                self = .items(items)
            } else {
                self = .string("")
            }
        }
    }

    private struct ErrorDetailItem: Decodable {
        let msg: String?
    }
}

/// Turns a Polar license key into a stored activation, and keeps that
/// activation honest afterwards.
///
/// There is no signing key: Polar issues the entitlement and Gancho records it.
/// A distributed build carries nothing an attacker could extract to mint
/// entitlements with.
public struct LicenseActivationService: Sendable {
    public enum Outcome: Sendable, Equatable {
        case activated(LicenseActivationRecord)
        case rejected(reason: String)
        case unreachable(reason: String)
    }

    /// What a re-check concluded about an activation Gancho already holds.
    public enum Refresh: Sendable, Equatable {
        /// Still valid; the record carries a fresh `lastValidatedAt`.
        case confirmed(LicenseActivationRecord)
        /// Polar says this license is no longer entitled — refunded, expired,
        /// revoked, or deactivated elsewhere. Drop Pro and forget the record.
        case revoked(reason: String)
        /// Could not reach Polar. The caller keeps the existing record and lets
        /// `LicenseEntitlementPolicy` decide whether grace still holds.
        case unreachable(reason: String)
    }

    private let authority: any LicenseAuthority
    private let now: @Sendable () -> Date

    /// The provider this service validates against.
    public var provider: LicenseProvider { authority.provider }

    /// Whether the active authority is configured to activate new keys.
    public var isConfiguredForActivation: Bool { authority.isConfiguredForActivation }

    public init(
        authority: any LicenseAuthority,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.authority = authority
        self.now = now
    }

    public init(
        validator: PolarValidator,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(authority: validator, now: now)
    }

    public func activate(licenseKey: String, instanceName: String) async -> Outcome {
        switch await authority.activate(licenseKey: licenseKey, instanceName: instanceName) {
        case .confirmed(let instanceID):
            let stamp = now()
            return .activated(
                LicenseActivationRecord(
                    licenseKey: licenseKey,
                    instanceID: instanceID,
                    activatedAt: stamp,
                    lastValidatedAt: stamp,
                    provider: authority.provider,
                    instanceName: instanceName))
        case .rejected(let reason):
            return .rejected(reason: reason)
        case .unreachable(let reason):
            return .unreachable(reason: reason)
        }
    }

    /// Asks the active authority whether a stored activation is still entitled.
    ///
    /// A record from a different (legacy) provider is never sent to the new
    /// endpoint so a provider switch cannot misinterpret 404s as revocation.
    public func refresh(_ record: LicenseActivationRecord) async -> Refresh {
        guard record.provider == authority.provider else {
            return .unreachable(reason: Self.providerMigrationReason)
        }
        switch await authority.validate(
            licenseKey: record.licenseKey, instanceID: record.instanceID)
        {
        case .confirmed:
            var refreshed = record
            refreshed.lastValidatedAt = now()
            return .confirmed(refreshed)
        case .rejected(let reason):
            return .revoked(reason: reason)
        case .unreachable(let reason):
            return .unreachable(reason: reason)
        }
    }

    /// Releases this install's slot so the license can move to another Mac.
    public func deactivate(_ record: LicenseActivationRecord) async -> Refresh {
        guard record.provider == authority.provider else {
            return .unreachable(reason: Self.providerMigrationReason)
        }
        switch await authority.deactivate(
            licenseKey: record.licenseKey, instanceID: record.instanceID)
        {
        case .confirmed: return .revoked(reason: "Deactivated on this Mac")
        case .rejected(let reason): return .revoked(reason: reason)
        case .unreachable(let reason): return .unreachable(reason: reason)
        }
    }

    private static let providerMigrationReason =
        "License was issued by a previous provider and awaits migration"
}

/// The Polar hosted checkout where a buyer purchases a direct-download license.
/// Injected at release build time via `GanchoPolarCheckoutURL`, falling back to
/// the public pricing section when unset in local or CI builds.
public enum PolarStore {
    public static let fallbackCheckoutURL = URL(string: "https://gancho.app/#pricing")!

    public static var checkoutURL: URL {
        checkoutURL(
            configuredURL: Bundle.main.object(
                forInfoDictionaryKey: PolarConfiguration.checkoutURLInfoPlistKey) as? String)
    }

    public static func checkoutURL(configuredURL: String?) -> URL {
        guard let raw = PolarConfiguration.normalizedValue(configuredURL),
            let components = URLComponents(string: raw),
            components.scheme?.lowercased() == "https",
            components.host?.isEmpty == false,
            components.user == nil,
            components.password == nil,
            let url = components.url
        else { return fallbackCheckoutURL }
        return url
    }
}
