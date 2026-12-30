import Foundation
import GRDB

extension StoreSnapshotMerge {
    // swiftlint:disable function_parameter_count
    /// Read-only simulation of `merge` against `store`, predicting duplicates
    /// and which clips of the archive `RetentionEngine.runPurge` would delete,
    /// including the ones already in the store.
    static func inspect(
        clips: [ClipRow],
        boards: [BoardArchiveRow],
        memberships: [BoardMembershipRow],
        archiveVersion: Int,
        into store: GRDBClipboardStore,
        policy: RetentionPolicy,
        now: Date,
        carryingAllCuration: Bool = false
    ) async throws -> InspectionResult {
        try await store.writer.read { db in
            var simulation = Simulation(carryingAllCuration: carryingAllCuration)
            for row in clips {
                try Task.checkCancellation()
                try simulation.add(row, in: db)
            }
            simulation.apply(
                memberships, boards: boards,
                createdBoardIDs: createdBoardIDs(from: boards, in: try PreexistingBoards(in: db)))

            let risk = assessRisk(of: simulation.clips, policy: policy, now: now)
            let inspection = GanchoArchive.RestoreInspection(
                archiveVersion: archiveVersion,
                totalClips: clips.count,
                newClips: simulation.clips.count(where: \.isNew),
                duplicateClips: simulation.duplicateCount,
                boardsInArchive: boards.count,
                atRiskByWindow: risk.byWindow,
                atRiskByExplicitExpiry: risk.byExplicitExpiry,
                atRiskBySensitive: risk.bySensitive,
                foreverKeepsVisibleOnFree: try foreverKeepsVisibleOnFree(
                    simulation.clips, oldestAtRisk: risk.oldestByWindow, now: now, in: db))
            return InspectionResult(
                inspection: inspection, protectableAtRiskClipIDs: risk.protectableIDs)
        }
    }

    /// Merge options that keep, as `protection` asks, the clips a purge would delete.
    static func options(
        for protection: GanchoArchive.RestoreProtection,
        clips: [ClipRow],
        boards: [BoardArchiveRow],
        memberships: [BoardMembershipRow],
        into store: GRDBClipboardStore,
        policy: RetentionPolicy,
        now: Date,
        carryingAllCuration: Bool = false
    ) async throws -> Options {
        // swiftlint:enable function_parameter_count
        if protection == .none { return Options(carriesAllCuration: carryingAllCuration) }
        let atRisk = try await inspect(
            clips: clips, boards: boards, memberships: memberships,
            archiveVersion: GanchoArchive.currentVersion, into: store, policy: policy, now: now,
            carryingAllCuration: carryingAllCuration
        ).protectableAtRiskClipIDs
        if case .putAtRiskInBoard(let name) = protection {
            return Options(
                protectionBoardName: name, atRiskClipIDs: atRisk,
                carriesAllCuration: carryingAllCuration)
        }
        return Options(
            pinAtRiskClipIDs: atRisk, atRiskClipIDs: atRisk,
            carriesAllCuration: carryingAllCuration)
    }

    private struct CopyKey: Hashable {
        let contentHash: String
        let sourceDeviceName: String?

        init(_ row: ClipRow) {
            contentHash = row.contentHash
            sourceDeviceName = row.sourceDeviceName
        }
    }

    /// A clip as the store would hold it after the merge.
    private struct SimulatedClip {
        var row: ClipRow
        let isNew: Bool
        var isPinned: Bool
        var isInBoard = false
        var archivedIDs: [String]
    }

    private struct Simulation {
        private let carryingAllCuration: Bool
        private(set) var clips: [SimulatedClip] = []
        private(set) var duplicateCount = 0
        private var newByID: [String: Int] = [:]
        private var newBlankHashByID: [String: Int] = [:]
        private var newByCopy: [CopyKey: Int] = [:]
        private var existing: [String: Int] = [:]
        /// Same split as `ClipMergeState`: clips that take the archived curation
        /// and clips that keep their own.
        private var curated: [String: Int] = [:]
        private var kept: [String: Int] = [:]

        init(carryingAllCuration: Bool) {
            self.carryingAllCuration = carryingAllCuration
        }

        mutating func add(_ row: ClipRow, in db: Database) throws {
            let id = canonicalID(row.id)
            let index: Int
            var appliesCuration = true
            var isSameText = true
            if let matched = newDuplicate(of: row, id: id) {
                duplicateCount += 1
                index = matched
            } else if let local = try findExistingDuplicate(for: row, in: db) {
                duplicateCount += 1
                index = try existing[local.id] ?? addExisting(local, in: db)
                appliesCuration = takesCuration(
                    of: row, local: local, carryingAll: carryingAllCuration)
                isSameText = !carryingAllCuration || hasText(of: row, in: local)
            } else {
                index = addNew(row, id: id)
            }
            clips[index].row = addingEdits(
                of: row, to: clips[index].row, isInserted: clips[index].isNew)
            clips[index].archivedIDs += [row.id, id]
            if appliesCuration {
                if row.isPinned { clips[index].isPinned = true }
                curated[id] = index
            } else if isSameText {
                kept[id] = index
            }
        }

        mutating func apply(
            _ memberships: [BoardMembershipRow], boards: [BoardArchiveRow],
            createdBoardIDs: Set<String>
        ) {
            let boardIDs = Set(boards.map { canonicalID($0.id) })
            for membership in memberships {
                let clipID = canonicalID(membership.clipID)
                let boardID = canonicalID(membership.boardID)
                guard boardIDs.contains(boardID),
                    let index = curated[clipID]
                        ?? (createdBoardIDs.contains(boardID) ? kept[clipID] : nil)
                else { continue }
                clips[index].isInBoard = true
            }
        }

        private func newDuplicate(of row: ClipRow, id: String) -> Int? {
            if row.contentHash.isEmpty { return newByID[id] }
            return newByCopy[CopyKey(row)] ?? newBlankHashByID[id]
        }

        private mutating func addExisting(_ row: ClipRow, in db: Database) throws -> Int {
            let isInBoard =
                try Bool.fetchOne(
                    db, sql: "SELECT EXISTS (SELECT 1 FROM clip_board WHERE clipID = ?)",
                    arguments: [row.id]) ?? false
            existing[row.id] = clips.count
            clips.append(
                SimulatedClip(
                    row: row, isNew: false, isPinned: row.isPinned, isInBoard: isInBoard,
                    archivedIDs: []))
            return clips.count - 1
        }

        private mutating func addNew(_ row: ClipRow, id: String) -> Int {
            let index = clips.count
            clips.append(SimulatedClip(row: row, isNew: true, isPinned: false, archivedIDs: []))
            if newByID[id] == nil { newByID[id] = index }
            if row.contentHash.isEmpty {
                if newBlankHashByID[id] == nil { newBlankHashByID[id] = index }
            } else if newByCopy[CopyKey(row)] == nil {
                newByCopy[CopyKey(row)] = index
            }
            return index
        }
    }

    private struct RiskAssessment {
        var byWindow = 0
        var byExplicitExpiry = 0
        var bySensitive = 0
        var protectableIDs: Set<String> = []
        var oldestByWindow: Date?
    }

    private static func assessRisk(
        of clips: [SimulatedClip], policy: RetentionPolicy, now: Date
    ) -> RiskAssessment {
        var risk = RiskAssessment()
        for clip in clips {
            let reason = policy.purgeReason(
                kind: ClipContentKind(rawValue: clip.row.kind),
                createdAt: clip.row.createdAt,
                expiresAt: clip.row.expiresAt,
                isPinned: clip.isPinned,
                isSnippet: clip.row.isSnippet,
                isSensitive: clip.row.isSensitive,
                isInBoard: clip.isInBoard,
                now: now)
            if clip.row.isSensitive, reason != nil {
                risk.bySensitive += 1
                continue
            }
            switch reason {
            case .window:
                risk.byWindow += 1
                risk.protectableIDs.formUnion(clip.archivedIDs)
                risk.oldestByWindow = min(risk.oldestByWindow ?? .distantFuture, clip.row.createdAt)
            case .explicitExpiry:
                risk.byExplicitExpiry += 1
                risk.protectableIDs.formUnion(clip.archivedIDs)
            case .sensitive:
                risk.bySensitive += 1
            case nil:
                break
            }
        }
        return risk
    }

    /// Whether `TierEnforcement` would leave the at-risk clips in view on Free
    /// once history never expires.
    private static func foreverKeepsVisibleOnFree(
        _ clips: [SimulatedClip], oldestAtRisk: Date?, now: Date, in db: Database
    ) throws -> Bool {
        guard let oldestAtRisk else { return true }
        guard oldestAtRisk >= now.addingTimeInterval(-FreeTierLimits.historyDays) else {
            return false
        }
        let local =
            try Int.fetchOne(
                db,
                sql: """
                    SELECT COUNT(*) FROM clip
                    WHERE isArchived = 0 AND isPinned = 0 AND isSnippet = 0 AND isSensitive = 0
                      AND id NOT IN (SELECT clipID FROM clip_board)
                      AND \(BareJWTLifetime.isNotRunningSQL)
                    """,
                arguments: [now]) ?? 0
        let added = clips.count {
            $0.isNew && !$0.isPinned && !$0.isInBoard && !$0.row.isSnippet && !$0.row.isSensitive
                && !BareJWTLifetime.isRunning(
                    kind: ClipContentKind(rawValue: $0.row.kind), isSensitive: $0.row.isSensitive,
                    expiresAt: $0.row.expiresAt, now: now)
        }
        return local + added <= FreeTierLimits.historyItems
    }
}
