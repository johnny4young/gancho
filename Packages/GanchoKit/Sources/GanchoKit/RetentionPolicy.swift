import Foundation

/// How long history lives. Snippets are exempt from all clauses; pins and
/// board members are exempt from everything except the sensitive lifetime.
public struct RetentionPolicy: Sendable, Equatable, Codable {
    /// Why `RetentionEngine.runPurge` would delete a clip under this policy.
    public enum PurgeReason: String, Sendable, Equatable {
        case sensitive
        case explicitExpiry
        case window
    }

    public enum Window: String, Sendable, Equatable, Codable, CaseIterable {
        case day = "24h"
        case week = "7d"
        case month = "30d"
        case quarter = "90d"
        case halfYear = "180d"
        case year = "365d"
        case never

        /// Seconds of life, nil = unlimited.
        public var lifetime: TimeInterval? {
            switch self {
            case .day: 86_400
            case .week: 7 * 86_400
            case .month: 30 * 86_400
            case .quarter: 90 * 86_400
            case .halfYear: 180 * 86_400
            case .year: 365 * 86_400
            case .never: nil
            }
        }
    }

    public var global: Window
    /// Per-kind overrides (e.g. images 7d while text keeps 90d) — the
    /// differentiator nobody in the market ships natively.
    public var perKind: [ClipContentKind: Window]
    /// Sensitive items self-destruct after this many seconds (default 10
    /// minutes, configurable).
    public var sensitiveLifetime: TimeInterval

    public init(
        global: Window = .year,
        perKind: [ClipContentKind: Window] = [:],
        sensitiveLifetime: TimeInterval = 600
    ) {
        self.global = global
        self.perKind = perKind
        self.sensitiveLifetime = sensitiveLifetime
    }

    /// Oldest allowed creation date for an optional kind (nil = keep forever).
    /// Unknown future kinds fall back to `global`, matching SQL's `NOT IN (...)`.
    public func cutoff(for kind: ClipContentKind?, now: Date) -> Date? {
        let window = kind.flatMap { perKind[$0] } ?? global
        guard let lifetime = window.lifetime else { return nil }
        return now.addingTimeInterval(-lifetime)
    }

    /// Oldest allowed creation date for a kind (nil = keep forever).
    public func cutoff(for kind: ClipContentKind, now: Date) -> Date? {
        cutoff(for: Optional(kind), now: now)
    }

    // swiftlint:disable function_parameter_count
    /// Predicts whether `RetentionEngine.runPurge` would delete a clip at `now`,
    /// matching every SQL clause in order.
    public func purgeReason(
        kind: ClipContentKind?,
        createdAt: Date,
        expiresAt: Date?,
        isPinned: Bool,
        isSnippet: Bool,
        isSensitive: Bool,
        isInBoard: Bool,
        now: Date
    ) -> PurgeReason? {
        if isSnippet { return nil }
        if isSensitive, createdAt <= now.addingTimeInterval(-sensitiveLifetime) {
            return .sensitive
        }
        if isPinned || isInBoard { return nil }
        if let expiresAt, expiresAt <= now { return .explicitExpiry }
        if BareJWTLifetime.isRunning(
            kind: kind, isSensitive: isSensitive, expiresAt: expiresAt, now: now)
        {
            return nil
        }
        if let cutoff = cutoff(for: kind, now: now), createdAt <= cutoff {
            return .window
        }
        return nil
    }

    // swiftlint:enable function_parameter_count

    /// Returns a policy with automatic window expiry turned off (global set to
    /// `.never` and finite per-kind overrides removed) while preserving
    /// `sensitiveLifetime`.
    public func keepingHistoryForever() -> RetentionPolicy {
        RetentionPolicy(
            global: .never,
            perKind: perKind.filter { $0.value.lifetime == nil },
            sensitiveLifetime: sensitiveLifetime)
    }

    /// Default global retention window for a brand-new local installation.
    static let freshInstallGlobalWindow: Window = .month

    private static let defaultsKey = "retention-policy"
    static let autoAssignedDefaultKey = "retention-policy-auto-assigned-default"
    /// Names the restore that last set the policy; any other save clears it.
    private static let restoreClaimKey = "retention-policy-restore-claim"

    private static func hasSavedPolicy(in defaults: UserDefaults) -> Bool {
        defaults.data(forKey: defaultsKey) != nil
    }

    private static func hasValidSavedPolicy(in defaults: UserDefaults) -> Bool {
        guard let data = defaults.data(forKey: defaultsKey) else { return false }
        return (try? JSONDecoder().decode(RetentionPolicy.self, from: data)) != nil
    }

    private static func hasExistingStore(in directory: URL, fileManager: FileManager) -> Bool {
        let markers = [
            GRDBClipboardStore.databaseFilename,
            ArchivedStoreRecovery.pendingRestoreJournalName,
            ArchivedStoreRecovery.claimedRestoreJournalName,
            ArchivedStoreRecovery.inProgressJournalName,
            StoreGenerationRecovery.journalName
        ]
        if markers.contains(where: {
            fileManager.fileExists(atPath: directory.appendingPathComponent($0).path)
        }) {
            return true
        }
        let entries = (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
        return entries.contains {
            $0.hasPrefix(ArchivedStoreRecovery.unreadablePrefix)
                || $0.hasPrefix(ArchivedStoreRecovery.replacedPrefix)
        }
    }

    /// True when the stored policy was assigned automatically on a fresh
    /// install and has not yet been customized or promoted for sync/restore.
    public static func isAutoAssignedDefault(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: autoAssignedDefaultKey)
    }

    public static func load(from defaults: UserDefaults) -> RetentionPolicy {
        guard let data = defaults.data(forKey: defaultsKey),
            let policy = try? JSONDecoder().decode(RetentionPolicy.self, from: data)
        else { return RetentionPolicy() }
        return policy
    }

    public func save(to defaults: UserDefaults) {
        save(to: defaults, autoAssigned: false)
    }

    /// Persists a policy update while keeping the auto-assigned fresh-install
    /// marker when `global` stayed at the untouched `.month` default (for
    /// example when only `sensitiveLifetime` or `perKind` changed).
    public func save(
        to defaults: UserDefaults,
        preservingAutoAssignedGlobalFrom previous: RetentionPolicy
    ) {
        let keepAutoAssigned =
            Self.isAutoAssignedDefault(in: defaults)
            && previous.global == Self.freshInstallGlobalWindow
            && global == Self.freshInstallGlobalWindow
        save(to: defaults, autoAssigned: keepAutoAssigned)
    }

    func save(to defaults: UserDefaults, autoAssigned: Bool) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
        defaults.set(autoAssigned, forKey: Self.autoAssignedDefaultKey)
        defaults.removeObject(forKey: Self.restoreClaimKey)
    }

    /// Copies a persisted policy from `legacy` to `shared` only when `legacy`
    /// holds one and `shared` does not. Never writes the fallback `.year` onto
    /// a fresh install.
    @discardableResult
    public static func adoptLegacyIfPresent(
        from legacy: UserDefaults, to shared: UserDefaults
    ) -> Bool {
        guard shared !== legacy, !hasValidSavedPolicy(in: shared),
            let data = legacy.data(forKey: defaultsKey),
            let policy = try? JSONDecoder().decode(RetentionPolicy.self, from: data)
        else { return false }
        policy.save(to: shared)
        return true
    }

    /// Runs at launch BEFORE the store database file is created.
    /// - Keeps any already-saved policy, promoting an untouched fresh-install
    ///   default when a scheduled restore is about to run. Waiting for the store
    ///   to open would lose the promotion if that open failed.
    /// - Pins `.year` for existing installs (`gancho.sqlite` already on disk).
    /// - Assigns `.month` for brand-new local installs, flagged as auto-assigned
    ///   so enabling iCloud sync or restoring a backup promotes it to `.year`
    ///   before older history can be purged or tombstoned.
    @discardableResult
    public static func bootstrapIfNeeded(
        in defaults: UserDefaults,
        storeDirectory: URL?,
        fileManager: FileManager = .default
    ) -> RetentionPolicy {
        if hasSavedPolicy(in: defaults) {
            if let storeDirectory, ArchivedStoreRecovery.hasPendingRestore(in: storeDirectory) {
                promoteAutoAssignedDefaultIfNeeded(in: defaults)
            }
            return load(from: defaults)
        }
        let existingStorePresent =
            storeDirectory.map {
                Self.hasExistingStore(in: $0, fileManager: fileManager)
            } ?? false
        if existingStorePresent {
            let existing = RetentionPolicy(global: .year)
            existing.save(to: defaults)
            return existing
        }
        let fresh = RetentionPolicy(global: freshInstallGlobalWindow)
        fresh.save(to: defaults, autoAssigned: true)
        return fresh
    }

    /// Promotes an untouched fresh-install default (`.month`) to `.year` before
    /// the first iCloud fetch or backup restore so older history is not pruned.
    /// Returns the promoted policy when changed, or `nil` when unchanged.
    @discardableResult
    public static func promoteAutoAssignedDefaultIfNeeded(
        in defaults: UserDefaults
    ) -> RetentionPolicy? {
        guard isAutoAssignedDefault(in: defaults) else { return nil }
        var policy = load(from: defaults)
        guard policy.global == freshInstallGlobalWindow else {
            defaults.set(false, forKey: autoAssignedDefaultKey)
            return nil
        }
        policy.global = .year
        policy.save(to: defaults)
        return policy
    }

    /// The policy that will govern a backup restore or archive merge once it
    /// starts, promoting an untouched fresh-install default in memory without
    /// mutating `defaults`.
    public static func effectivePolicyForRestore(in defaults: UserDefaults) -> RetentionPolicy {
        var policy = load(from: defaults)
        if isAutoAssignedDefault(in: defaults), policy.global == freshInstallGlobalWindow {
            policy.global = .year
        }
        return policy
    }

    /// Runs a restore or an import under the policy it needs: an untouched
    /// fresh-install default promoted to 1 year, or no limit with
    /// `keepingForever`. `didChange` mirrors each change for a shell that holds
    /// the policy in memory.
    ///
    /// A failure brings the previous policy back unless another restore or any
    /// save touched it meanwhile. The promotion stays when `syncIsOn`: the 30-day
    /// default would delete the older history sync brought in, on every device.
    public static func withRestorePolicy<T>(
        in defaults: UserDefaults,
        keepingForever: Bool = false,
        isolation: isolated (any Actor)? = #isolation,
        syncIsOn: () -> Bool,
        didChange: (RetentionPolicy) -> Void = { _ in },
        _ work: (RetentionPolicy) async throws -> T
    ) async rethrows -> T {
        let previous = load(from: defaults)
        let promoted = effectivePolicyForRestore(in: defaults)
        let policy = keepingForever ? promoted.keepingHistoryForever() : promoted
        if policy != previous {
            didChange(policy)
            policy.save(to: defaults)
        }
        // Claimed even when nothing changed, so an overlapping restore that fails
        // does not bring back a limit this one relies on.
        let claim = UUID().uuidString
        defaults.set(claim, forKey: restoreClaimKey)
        do {
            return try await work(policy)
        } catch {
            if policy != previous, defaults.string(forKey: restoreClaimKey) == claim {
                let rollback = syncIsOn() ? promoted : previous
                didChange(rollback)
                // After `didChange`, whose own save clears the marker.
                rollback.save(to: defaults, autoAssigned: rollback != promoted)
            }
            throw error
        }
    }
}

/// What one purge run removed — persisted to the purge log so the Privacy
/// Center can show "X items cleaned up" without ever knowing what they were.
public struct PurgeSummary: Sendable, Equatable, Codable {
    public var expiredByOwnDate: Int
    public var sensitiveExpired: Int
    public var byKindWindow: Int
    public var byGlobalWindow: Int
    public var orphanedBlobsRemoved: Int

    public var totalRowsPurged: Int {
        expiredByOwnDate + sensitiveExpired + byKindWindow + byGlobalWindow
    }

    public init(
        expiredByOwnDate: Int = 0, sensitiveExpired: Int = 0,
        byKindWindow: Int = 0, byGlobalWindow: Int = 0, orphanedBlobsRemoved: Int = 0
    ) {
        self.expiredByOwnDate = expiredByOwnDate
        self.sensitiveExpired = sensitiveExpired
        self.byKindWindow = byKindWindow
        self.byGlobalWindow = byGlobalWindow
        self.orphanedBlobsRemoved = orphanedBlobsRemoved
    }
}
