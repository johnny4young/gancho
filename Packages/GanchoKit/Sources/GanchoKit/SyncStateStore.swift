import Foundation

/// Persistence for a sync transport's opaque state. The shared app controller
/// owns the file location while concrete transports decide what bytes mean.
public struct SyncStateStore: Sendable {
    public let load: @Sendable () -> Data?
    public let save: @Sendable (Data) throws -> Void
    public let remove: @Sendable () -> Void

    public init(
        load: @escaping @Sendable () -> Data?,
        save: @escaping @Sendable (Data) throws -> Void,
        remove: @escaping @Sendable () -> Void = {}
    ) {
        self.load = load
        self.save = save
        self.remove = remove
    }

    /// The engine checkpoint beside the store, and the poll checkpoint beside it.
    public static let filename = "sync-state.plist"

    public static func pollURL(for stateURL: URL) -> URL {
        stateURL.appendingPathExtension("poll")
    }

    public static let pollFilename = pollURL(for: URL(fileURLWithPath: filename)).lastPathComponent

    /// Missing/unreadable state permits a refetch, but failed writes throw:
    /// callers must not claim a checkpoint was durably saved when it was not.
    public static func file(at url: URL) -> SyncStateStore {
        SyncStateStore(
            load: { try? Data(contentsOf: url) },
            save: { try PrivateFilePermissions.writePrivateAtomically($0, to: url) },
            remove: { try? FileManager.default.removeItem(at: url) })
    }
}
