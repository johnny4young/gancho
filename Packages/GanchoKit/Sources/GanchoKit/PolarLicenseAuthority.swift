import Foundation

/// Talks to Polar's Customer Portal License Keys API (`/v1/customer-portal/license-keys`)
/// behind ``LicenseAuthority``. Pins both `organization_id` and `benefit_id` so keys
/// from unrelated Polar organizations or benefits fail closed on activation and
/// missing identity fields on validation preserve offline grace instead of confirming.
public struct PolarLicenseAuthority: LicenseAuthority, Sendable {
    public typealias Transport = LemonSqueezyValidator.Transport

    public static let defaultEndpoint = URL(
        string: "https://api.polar.sh/v1/customer-portal/license-keys")!

    public var provider: LicenseProvider { .polar }

    public let organizationID: String
    public let benefitID: String
    private let endpoint: URL
    private let transport: Transport

    private static let foreignKeyReason = "This license key is not for Gancho Pro."
    private static let unrecognizedResponseReason =
        "Polar returned an unexpected response; try again later."

    private enum Operation: String {
        case activate
        case validate
        case deactivate
    }

    public init(
        organizationID: String,
        benefitID: String,
        endpoint: URL = PolarLicenseAuthority.defaultEndpoint,
        transport: @escaping Transport
    ) {
        self.organizationID = organizationID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.benefitID = benefitID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.endpoint = endpoint
        self.transport = transport
    }

    public func activate(
        licenseKey: String, instanceName: String
    ) async -> LicenseAuthorityResult {
        guard !organizationID.isEmpty, !benefitID.isEmpty else {
            return .unreachable(reason: "Polar licensing is not configured in this build.")
        }
        let body: [String: Any] = [
            "key": licenseKey,
            "organization_id": organizationID,
            "label": instanceName
        ]
        return await post(operation: .activate, body: body) { data, statusCode in
            guard (200...299).contains(statusCode) else {
                return Self.nonSuccessResult(
                    operation: .activate, statusCode: statusCode, data: data)
            }
            guard
                let response = try? JSONDecoder().decode(PolarActivationResponse.self, from: data),
                let activationID = response.id, !activationID.isEmpty
            else {
                return .unreachable(reason: Self.unrecognizedResponseReason)
            }
            guard let keyMeta = response.licenseKey,
                keyMeta.organizationID == organizationID,
                keyMeta.benefitID == benefitID
            else {
                return .rejected(reason: Self.foreignKeyReason)
            }
            guard keyMeta.status == "granted" else {
                return .rejected(reason: Self.statusRejectionReason(keyMeta.status))
            }
            return .confirmed(instanceID: activationID)
        }
    }

    public func validate(
        licenseKey: String, instanceID: String
    ) async -> LicenseAuthorityResult {
        guard !organizationID.isEmpty, !benefitID.isEmpty else {
            return .unreachable(reason: "Polar licensing is not configured in this build.")
        }
        let body: [String: Any] = [
            "key": licenseKey,
            "organization_id": organizationID,
            "benefit_id": benefitID,
            "activation_id": instanceID
        ]
        return await post(operation: .validate, body: body) { data, statusCode in
            guard (200...299).contains(statusCode) else {
                return Self.nonSuccessResult(
                    operation: .validate, statusCode: statusCode, data: data)
            }
            guard let response = try? JSONDecoder().decode(PolarValidateResponse.self, from: data),
                let status = response.status
            else {
                // Unknown response shape keeps offline grace instead of mass revocation.
                return .unreachable(reason: Self.unrecognizedResponseReason)
            }
            if let org = response.organizationID, org != organizationID {
                return .rejected(reason: Self.foreignKeyReason)
            }
            if let benefit = response.benefitID, benefit != benefitID {
                return .rejected(reason: Self.foreignKeyReason)
            }
            if let activation = response.activation?.id, activation != instanceID {
                return .rejected(reason: "This license activation no longer matches this Mac.")
            }
            // Require explicit identity before confirming so a schema shift never
            // resets the 30-day grace clock blindly.
            guard response.organizationID == organizationID, response.benefitID == benefitID else {
                return .unreachable(reason: Self.unrecognizedResponseReason)
            }
            switch status {
            case "granted":
                return .confirmed(instanceID: instanceID)
            case "revoked", "disabled", "expired":
                return .rejected(reason: Self.statusRejectionReason(status))
            default:
                return .unreachable(reason: Self.unrecognizedResponseReason)
            }
        }
    }

    public func deactivate(
        licenseKey: String, instanceID: String
    ) async -> LicenseAuthorityResult {
        guard !organizationID.isEmpty, !benefitID.isEmpty else {
            return .unreachable(reason: "Polar licensing is not configured in this build.")
        }
        let body: [String: Any] = [
            "key": licenseKey,
            "organization_id": organizationID,
            "activation_id": instanceID
        ]
        return await post(operation: .deactivate, body: body) { data, statusCode in
            if (200...299).contains(statusCode) {
                return .confirmed(instanceID: instanceID)
            }
            return Self.nonSuccessResult(operation: .deactivate, statusCode: statusCode, data: data)
        }
    }

    // MARK: - HTTP & decoding

    private func post(
        operation: Operation,
        body: [String: Any],
        interpret: (Data, Int) -> LicenseAuthorityResult
    ) async -> LicenseAuthorityResult {
        var request = URLRequest(url: endpoint.appendingPathComponent(operation.rawValue))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let encoded = try? JSONSerialization.data(withJSONObject: body) else {
            return .unreachable(reason: "Could not encode licensing request.")
        }
        request.httpBody = encoded

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport(request)
        } catch {
            return .unreachable(reason: error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            return .unreachable(reason: Self.unrecognizedResponseReason)
        }
        return interpret(data, http.statusCode)
    }

    /// Maps non-2xx responses strictly by Polar's typed OpenAPI error schemas so
    /// schema mismatches (`422`), retired routes (bare `404`), proxies/WAFs
    /// (`401`/`403`/`408`), or shutdowns (`410`) preserve offline grace instead
    /// of triggering mass revocation.
    private static func nonSuccessResult(
        operation: Operation, statusCode: Int, data: Data
    ) -> LicenseAuthorityResult {
        guard let payload = try? JSONDecoder().decode(PolarErrorResponse.self, from: data),
            let errorType = payload.trimmedError,
            let detail = payload.trimmedDetail
        else {
            return .unreachable(reason: "Licensing service returned HTTP \(statusCode).")
        }
        switch (operation, statusCode, errorType) {
        case (_, 404, "ResourceNotFound"):
            return .rejected(reason: detail)
        case (.activate, 403, "NotPermitted"):
            return .rejected(reason: detail)
        default:
            return .unreachable(reason: "Licensing service returned HTTP \(statusCode).")
        }
    }

    private static func statusRejectionReason(_ status: String?) -> String {
        switch status {
        case "revoked": "This license key has been revoked."
        case "disabled": "This license key is disabled."
        case "expired": "This license key has expired."
        default: "This license key is not active."
        }
    }
}

private struct PolarActivationResponse: Decodable {
    let id: String?
    let licenseKey: PolarLicenseKeyMeta?

    enum CodingKeys: String, CodingKey {
        case id
        case licenseKey = "license_key"
    }
}

private struct PolarLicenseKeyMeta: Decodable {
    let organizationID: String?
    let benefitID: String?
    let status: String?

    enum CodingKeys: String, CodingKey {
        case organizationID = "organization_id"
        case benefitID = "benefit_id"
        case status
    }
}

private struct PolarValidateResponse: Decodable {
    let organizationID: String?
    let benefitID: String?
    let status: String?
    let activation: PolarActivationMeta?

    enum CodingKeys: String, CodingKey {
        case organizationID = "organization_id"
        case benefitID = "benefit_id"
        case status
        case activation
    }
}

private struct PolarActivationMeta: Decodable {
    let id: String?
}

private struct PolarErrorResponse: Decodable {
    let error: String?
    let detail: String?

    var trimmedError: String? {
        guard let value = error?.trimmingCharacters(in: .whitespacesAndNewlines),
            !value.isEmpty
        else { return nil }
        return value
    }

    var trimmedDetail: String? {
        guard let value = detail?.trimmingCharacters(in: .whitespacesAndNewlines),
            !value.isEmpty
        else { return nil }
        return value
    }
}

/// Resolves the direct-download ``LicenseAuthority`` from Info.plist build
/// settings: uses Polar when both `GanchoPolarOrganizationID` and
/// `GanchoPolarBenefitID` are present and expanded, otherwise Lemon Squeezy.
public enum DirectDownloadAuthorityFactory: Sendable {
    public struct PolarConfiguration: Sendable, Equatable {
        public let organizationID: String
        public let benefitID: String
        public let endpoint: URL

        public init(
            organizationID: String,
            benefitID: String,
            endpoint: URL = PolarLicenseAuthority.defaultEndpoint
        ) {
            self.organizationID = organizationID
            self.benefitID = benefitID
            self.endpoint = endpoint
        }
    }

    public static let polarOrganizationIDKey = "GanchoPolarOrganizationID"
    public static let polarBenefitIDKey = "GanchoPolarBenefitID"
    public static let polarCheckoutURLKey = "GanchoPolarCheckoutURL"

    public static func polarConfiguration(
        from infoDictionary: [String: Any]?
    ) -> PolarConfiguration? {
        guard let infoDictionary,
            let rawOrg = infoDictionary[polarOrganizationIDKey] as? String,
            let rawBenefit = infoDictionary[polarBenefitIDKey] as? String
        else {
            return nil
        }
        let org = rawOrg.trimmingCharacters(in: .whitespacesAndNewlines)
        let benefit = rawBenefit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !org.isEmpty, !benefit.isEmpty,
            !org.hasPrefix("$("), !benefit.hasPrefix("$(")
        else {
            return nil
        }
        return PolarConfiguration(organizationID: org, benefitID: benefit)
    }

    /// Resolves the checkout URL matching the build's active direct-download
    /// authority so buyers never purchase a key from the wrong provider.
    public static func checkoutURL(from infoDictionary: [String: Any]?) -> URL {
        if polarConfiguration(from: infoDictionary) != nil,
            let raw = infoDictionary?[polarCheckoutURLKey] as? String
        {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !trimmed.hasPrefix("$("),
                let url = URL(string: trimmed), url.scheme == "https"
            {
                return url
            }
        }
        return LemonSqueezyStore.checkoutURL
    }

    public static func makeAuthority(
        infoDictionary: [String: Any]?,
        transport: @escaping LemonSqueezyValidator.Transport
    ) -> any LicenseAuthority {
        if let polar = polarConfiguration(from: infoDictionary) {
            return PolarLicenseAuthority(
                organizationID: polar.organizationID,
                benefitID: polar.benefitID,
                endpoint: polar.endpoint,
                transport: transport)
        }
        return LemonSqueezyValidator(transport: transport)
    }
}
