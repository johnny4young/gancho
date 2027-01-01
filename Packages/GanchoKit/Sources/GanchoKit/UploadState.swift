import Foundation
import GRDB

/// Whether a clip has reached iCloud, for the peek's sync fact.
public enum ClipUploadState: Sendable, Equatable {
    /// Never uploaded, or edited since its last upload.
    case waiting
    case synced
    /// Too large for iCloud, so it exists only on this device.
    case localOnly
}

/// Metadata only: no payload is read or decrypted.
public protocol UploadStateProviding: Sendable {
    /// Nil for an unknown id and for a secret, which never syncs.
    func uploadState(id: UUID) async throws -> ClipUploadState?
}

extension GRDBClipboardStore: UploadStateProviding {
    public func uploadState(id: UUID) async throws -> ClipUploadState? {
        try await writer.read { db in
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT \(Self.pendingUploadPredicate) AS waiting, needsUpload = -1 AS local
                        FROM clip WHERE id = ? AND \(ClipSafePresentation.isUnprotectedSQL())
                        """,
                    arguments: [id.uuidString])
            else { return nil }
            if row["waiting"] { return .waiting }
            return row["local"] ? .localOnly : .synced
        }
    }
}
