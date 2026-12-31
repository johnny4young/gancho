import Foundation

/// `PurchaseHandling` for the direct-download channel: Pro comes from a Polar
/// license the user activates once, recorded in the Keychain and re-confirmed
/// with Polar on a schedule. Polar is the authority — this build mints nothing
/// and carries no signing key, so there is no secret in it to extract. This
/// handler is wired only in the `GANCHO_DIRECT_DOWNLOAD` build; the App Store
/// build uses `StoreKitPurchaseHandler`.
@MainActor
public final class LicenseKeyPurchaseHandler: PurchaseHandling {
    private let store: any LicenseTokenStore
    private let activation: LicenseActivationService
    private let makeInstanceName: @Sendable () -> String
    private var cachedInstanceName: String?
    private let now: @Sendable () -> Date
    private let diagnostics: DiagnosticLog?
    private var recordedUnconfiguredDiagnostic = false
    /// Set when Polar revoked this license during this run. The record
    /// is cleared too, but a Keychain write can fail — and a revocation that
    /// only half-applied must still drop Pro, so the decision sticks for the
    /// session no matter what storage did.
    private var revokedThisSession = false
    /// Admission token for asynchronous license operations. A response may
    /// change local state only while it still owns the current operation.
    private var operationID = UUID()
    private var refreshID = UUID()

    public init(
        store: any LicenseTokenStore,
        activation: LicenseActivationService,
        makeInstanceName: @escaping @Sendable () -> String = { LicenseInstanceName.generate() },
        now: @escaping @Sendable () -> Date = { Date() },
        diagnostics: DiagnosticLog? = nil
    ) {
        self.store = store
        self.activation = activation
        self.makeInstanceName = makeInstanceName
        self.now = now
        self.diagnostics = diagnostics
    }

    convenience init(
        store: any LicenseTokenStore,
        activation: LicenseActivationService,
        instanceName: String,
        now: @escaping @Sendable () -> Date = { Date() },
        diagnostics: DiagnosticLog? = nil
    ) {
        self.init(
            store: store, activation: activation, makeInstanceName: { instanceName }, now: now,
            diagnostics: diagnostics)
    }

    /// Anonymous instance label persisted for this Mac's active license, if
    /// present on the stored record (nil on pre-existing, revoked, or empty records).
    public var activatedInstanceName: String? {
        guard let name = storedRecord()?.instanceName, !name.isEmpty else { return nil }
        return name
    }

    convenience init(
        store: any LicenseTokenStore,
        authority: any LicenseAuthority,
        instanceName: String,
        now: @escaping @Sendable () -> Date = { Date() },
        diagnostics: DiagnosticLog? = nil
    ) {
        self.init(
            store: store,
            activation: LicenseActivationService(authority: authority, now: now),
            instanceName: instanceName,
            now: now,
            diagnostics: diagnostics)
    }

    /// Best-effort release of the slot a re-activation replaced.
    private(set) var priorSlotRelease: Task<Void, Never>?

    public var activeProvider: LicenseProvider { activation.provider }

    /// True when the stored Pro activation belongs to a previous/legacy
    /// provider and should be migrated in Settings → Pro.
    public var needsMigration: Bool {
        LicenseEntitlementPolicy.needsMigration(storedRecord(), activeProvider: activation.provider)
    }

    nonisolated public var isPurchaseAvailable: Bool { true }

    public func availableProducts() async -> [ProProduct] { ProCatalog.all }

    /// The purchase itself happens on Polar's checkout; the user then pastes
    /// the key (`activate`). There is no in-app transaction to drive here, so
    /// this reports failure rather than a cancellation that never happened.
    public func purchase(_ plan: ProProduct.Plan) async throws -> PurchaseOutcome { .failed }

    public func restorePurchases() async throws -> Bool { await currentTier() == .pro }

    /// What the stored activation is worth right now, read WITHOUT touching the
    /// network. Surfaced so the paywall can tell "never bought" apart from
    /// "bought, but we haven't been able to confirm it lately".
    public var entitlement: LicenseEntitlement {
        LicenseEntitlementPolicy.entitlement(
            for: storedRecord(), now: now(), activeProvider: activation.provider,
            isAuthorityConfigured: activation.isConfiguredForActivation)
    }

    /// Launch is never gated on the licensing service being reachable.
    /// `refreshIfNeeded()` is what eventually re-confirms or revokes.
    public func currentTier() async -> UserTier {
        entitlement == .pro ? .pro : .free
    }

    /// Asks the active authority again when the stored record is due, and
    /// applies the answer: a confirmation refreshes the grace clock, a
    /// rejection clears the record so Pro drops, and an unreachable network or
    /// legacy-provider mismatch changes nothing.
    ///
    /// Safe to call on every launch — it no-ops until the record is due.
    @discardableResult
    public func refreshIfNeeded() async -> UserTier {
        guard let record = storedRecord(), record.provider == activation.provider else {
            return await currentTier()
        }
        guard activation.isConfiguredForActivation else {
            recordUnconfiguredDiagnostic()
            return await currentTier()
        }
        guard
            LicenseEntitlementPolicy.needsRevalidation(
                record, now: now(), activeProvider: activation.provider,
                isAuthorityConfigured: activation.isConfiguredForActivation)
        else { return await currentTier() }
        return await refresh(record)
    }

    /// Re-checks immediately, ignoring the schedule. Legacy-provider records
    /// skip remote validation so a provider switch never revokes Pro.
    @discardableResult
    public func recheckNow() async -> UserTier {
        guard let record = storedRecord(), record.provider == activation.provider else {
            return await currentTier()
        }
        guard activation.isConfiguredForActivation else {
            recordUnconfiguredDiagnostic()
            return await currentTier()
        }
        return await refresh(record)
    }

    private func recordUnconfiguredDiagnostic() {
        guard !recordedUnconfiguredDiagnostic else { return }
        recordedUnconfiguredDiagnostic = true
        diagnostics?.record(
            "License",
            "Polar identifiers are missing in this build; skipping revalidation and keeping Pro.",
            at: now())
    }

    /// The single place a refresh verdict changes local state, so the scheduled
    /// and on-demand paths can never drift apart.
    private func refresh(_ record: LicenseActivationRecord) async -> UserTier {
        // A background refresh cannot supersede a user's pending activation.
        // It still needs its own latest-request fence within this generation.
        let operation = operationID
        let request = UUID()
        refreshID = request
        let outcome = await activation.refresh(record)
        let current = storedRecord()
        guard operationID == operation, refreshID == request,
            current?.licenseKey == record.licenseKey,
            current?.instanceID == record.instanceID
        else { return await currentTier() }
        switch outcome {
        case .confirmed(let refreshed):
            try? persist(refreshed)
        case .revoked:
            revokedThisSession = true
            cachedInstanceName = nil
            try? store.clear()
        case .unreachable:
            break
        }
        return await currentTier()
    }

    /// Releases this Mac's activation slot with Polar and forgets the license
    /// locally. The local record is cleared even when the call cannot reach
    /// Polar: the user asked to sign out here, and the slot can be reclaimed
    /// from their Polar customer portal.
    public func deactivate() async -> LicenseActivationResult {
        let record = storedRecord()
        _ = beginOperation()
        revokedThisSession = true
        cachedInstanceName = nil
        // Local sign-out takes effect before the network suspension. An older
        // deactivation response never clears a later verified activation.
        var storageFailure: String?
        do { try store.clear() } catch { storageFailure = error.localizedDescription }
        guard let record, record.provider == activation.provider else {
            return storageFailure.map { .storageUnavailable(reason: $0) } ?? .activated
        }
        let outcome = await activation.deactivate(record)
        if let storageFailure { return .storageUnavailable(reason: storageFailure) }
        if case .unreachable(let reason) = outcome {
            return .networkUnavailable(reason: reason)
        }
        return .activated
    }

    /// Activates the key with Polar, records the result, and reports a
    /// distinguishable outcome so the UI can guide the user. `activate(_:)` (the
    /// Bool convenience) is derived from this by the protocol default.
    public func activateResult(licenseKey: String) async -> LicenseActivationResult {
        guard activation.isConfiguredForActivation else { return .notLicensable }
        let trimmed = licenseKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .invalidKey(reason: "Empty key") }
        let priorRecord = storedRecord()
        let operation = beginOperation()
        let label = resolvedInstanceName()
        switch await activation.activate(licenseKey: trimmed, instanceName: label) {
        case .activated(let record):
            guard operationID == operation else {
                return await releaseSuperseded(record)
            }
            // Persist, then confirm it reads back. A Keychain write can fail; if
            // it does, release the newly consumed Polar seat so it isn't leaked.
            do {
                try persist(record)
            } catch {
                _ = await activation.deactivate(record)
                return .storageUnavailable(reason: error.localizedDescription)
            }
            // Compare identity, not the whole record: the stamps round-trip
            // through ISO-8601, which drops sub-second precision, so a
            // byte-equality check here would fail every successful activation.
            // What must be proven is that the license survived the write.
            let stored = persistedRecord()
            guard stored?.licenseKey == record.licenseKey,
                stored?.instanceID == record.instanceID
            else {
                _ = await activation.deactivate(record)
                return .storageUnavailable(reason: "The license did not persist on this device")
            }
            revokedThisSession = false
            _ = beginOperation()  // Fence refreshes started during this activation.
            if let priorRecord,
                priorRecord.provider == activation.provider,
                priorRecord.instanceID != record.instanceID
            {
                // The new license is saved; a slow release must not delay Pro.
                priorSlotRelease = Task { [activation] in
                    _ = await activation.deactivate(priorRecord)
                }
            }
            return .activated
        case .rejected(let reason):
            return .invalidKey(reason: reason)
        case .unreachable(let reason):
            return .networkUnavailable(reason: reason)
        }
    }

    /// A newer action owns local state, but Polar already spent an
    /// activation slot on this reply. Release it, unless it is the very
    /// instance the newer action stored, so the seat is not stuck. Rejected and
    /// unreachable replies change no local state, so they report as they are.
    private func releaseSuperseded(
        _ record: LicenseActivationRecord
    ) async -> LicenseActivationResult {
        if persistedRecord()?.instanceID != record.instanceID {
            _ = await activation.deactivate(record)
        }
        return .storageUnavailable(reason: "A newer license action superseded this request")
    }

    /// The record travels through the existing string-shaped Keychain store as
    /// JSON, so the storage layer and its access-group behavior are unchanged.
    private func storedRecord() -> LicenseActivationRecord? {
        guard !revokedThisSession else { return nil }
        return persistedRecord()
    }

    /// Readback for admission is independent of the old revocation latch.
    /// Only a verified new record may clear that latch.
    private func persistedRecord() -> LicenseActivationRecord? {
        guard let raw = store.load(), let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder.license.decode(LicenseActivationRecord.self, from: data)
    }

    private func resolvedInstanceName() -> String {
        if let existing = storedRecord()?.instanceName, !existing.isEmpty {
            cachedInstanceName = existing
            return existing
        }
        if let cachedInstanceName, !cachedInstanceName.isEmpty {
            return cachedInstanceName
        }
        let generated = makeInstanceName()
        cachedInstanceName = generated
        return generated
    }

    private func beginOperation() -> UUID {
        let operation = UUID()
        operationID = operation
        return operation
    }

    private func persist(_ record: LicenseActivationRecord) throws {
        let data = try JSONEncoder.license.encode(record)
        guard let json = String(bytes: data, encoding: .utf8) else {
            throw RecordCodingError.notUTF8
        }
        try store.save(json)
    }

    private enum RecordCodingError: Error { case notUTF8 }
}
