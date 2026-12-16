import ClipboardCore
import Foundation
import GanchoAI
import GanchoKit

/// One text copy as the monitor saw it.
public struct CopyObservation: Equatable, Sendable {
    public let text: String
    public let sourceAppBundleID: String?
    public let change: PasteboardCapture.ChangeStamp

    public init(text: String, sourceAppBundleID: String?, change: PasteboardCapture.ChangeStamp) {
        self.text = text
        self.sourceAppBundleID = sourceAppBundleID
        self.change = change
    }

    /// Text with a monitor stamp, using the plain companion of a rich copy;
    /// anything else never merges.
    public init?(_ capture: PasteboardCapture) {
        let plainText: String?
        switch capture.payload {
        case .text(let text): plainText = text
        case .richText(_, let plain), .html(_, let plain): plainText = plain
        case .image, .fileReferences: plainText = nil
        }
        guard let change = capture.change, let plainText,
            !plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        self.init(text: plainText, sourceAppBundleID: capture.sourceAppBundleID, change: change)
    }
}

/// The same text copied twice from the same app, as the very next change and
/// inside the window. A change folded into one poll never counts: the copy
/// between them was never seen.
public enum DoubleCopyDetector {
    public static let window: TimeInterval = 0.6

    public static func isDoubleCopy(
        _ current: CopyObservation, after previous: CopyObservation
    )
        -> Bool
    {
        current.text == previous.text
            && current.sourceAppBundleID == previous.sourceAppBundleID
            && current.change.count == previous.change.count + 1
            && (0...window).contains(
                current.change.observedAt.timeIntervalSince(previous.change.observedAt))
    }
}

/// Remembers which clip each capture landed in, so a double copy knows the
/// clip to append to and the throwaway clip its first copy made.
public struct DoubleCopyMerger: Sendable {
    public enum Decision: Equatable, Sendable {
        case ingest
        /// Append `text` to `target`; `discard` is the clip the first copy created.
        case merge(text: String, target: UUID, discard: UUID?)
    }

    private struct Pending: Sendable {
        let observation: CopyObservation
        let priorClipID: UUID?
        let createdClipID: UUID?
    }

    /// The clip the latest capture or merge landed in.
    private var newestClipID: UUID?
    private var pending: Pending?

    public init() {}

    public func decide(_ observation: CopyObservation?) -> Decision {
        guard let observation, let pending, let target = pending.priorClipID,
            DoubleCopyDetector.isDoubleCopy(observation, after: pending.observation)
        else { return .ingest }
        return .merge(text: observation.text, target: target, discard: pending.createdClipID)
    }

    /// A capture was stored as `clipID`. Only a fresh, plain clip can pair
    /// with the next copy, and never with itself.
    public mutating func didIngest(
        _ observation: CopyObservation?, clipID: UUID, isNew: Bool, canPair: Bool
    ) {
        let prior = newestClipID
        newestClipID = clipID
        pending = observation.flatMap {
            canPair && prior != clipID
                ? Pending(observation: $0, priorClipID: prior, createdClipID: isNew ? clipID : nil)
                : nil
        }
    }

    /// The merge landed: the next double copy appends to the same clip.
    public mutating func didMerge(into target: UUID) {
        newestClipID = target
    }

    /// Drops references to deleted clips so a subsequent double copy never
    /// targets or discards a clip that is already gone.
    public mutating func didDelete(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        if let newest = newestClipID, ids.contains(newest) {
            newestClipID = nil
        }
        if let current = pending,
            current.priorClipID.map(ids.contains) == true
                || current.createdClipID.map(ids.contains) == true
        {
            pending = nil
        }
    }

    /// Clears remembered merge state after a bulk history clear or store reset.
    public mutating func reset() {
        newestClipID = nil
        pending = nil
    }
}

/// Appends a double copy to the clip before it, re-checking the merged text
/// for secrets and masked kinds, then drops the clip the first copy created.
/// Also re-joins a merged clip with another separator and splits it back.
public struct ClipMergeWorkflow: Sendable {
    public enum Outcome: Equatable, Sendable {
        case merged(ClipItem, text: String, partCount: Int)
        case refused
    }

    public enum SplitOutcome: Equatable, Sendable {
        /// The clip each part landed in, in part order (a part that matches an
        /// existing clip lands there); the merged clip is gone.
        case split([UUID])
        /// Some parts were saved and the merged clip was kept.
        case failed(saved: [UUID])
        case refused
    }

    /// What the store must still hold for a merge to land.
    private enum MergeBase {
        case text(String)
        case richText(contentHash: String)
    }

    private let classifier: RuleClassifier
    private let detector: SensitiveDataDetector
    private let exceptions: SecretDetectionPolicy

    /// `exceptions` honors only clips the user marked "Not a secret"; disabled
    /// categories never relax a merge.
    public init(
        classifier: RuleClassifier = RuleClassifier(),
        detector: SensitiveDataDetector = SensitiveDataDetector(),
        exceptions: SecretDetectionPolicy = .default
    ) {
        self.classifier = classifier
        self.detector = detector
        self.exceptions = exceptions.exceptionsOnly
    }

    private static func fitsTextCap(_ text: String) -> Bool {
        text.utf8.count <= CaptureSizeLimits.default.maxTextBytes
    }

    public func merge(
        _ text: String, into target: UUID, discarding discard: UUID?,
        store: any ClipReading & ClipMerging, deletion: @Sendable ([UUID]) async -> Void,
        engine: any SyncEngine
    ) async -> Outcome {
        guard let (item, current, base) = await mergeableText(target, store: store) else {
            return .refused
        }
        let existing = item.parts?.split(current) ?? [current]
        let separator = item.parts?.separator ?? .newline
        guard let joined = ClipParts.join(existing + [text], separator: separator),
            Self.fitsTextCap(joined.0)
        else {
            return .refused
        }
        let outcome = await write(
            target, expecting: base, joined, movesToTop: true, store: store, engine: engine)
        if case .merged = outcome, let discard, discard != target { await deletion([discard]) }
        return outcome
    }

    /// Re-joins a merged clip's parts with `separator`, in place.
    public func rejoin(
        _ target: UUID, with separator: ClipParts.Separator,
        store: any ClipReading & ClipMerging, engine: any SyncEngine
    ) async -> Outcome {
        guard let (item, current) = await editableText(target, store: store),
            let parts = item.parts, parts.separator != separator,
            let rejoined = parts.rejoined(current, with: separator), Self.fitsTextCap(rejoined.0)
        else { return .refused }
        return await write(
            target, expecting: .text(current), rejoined, movesToTop: false, store: store,
            engine: engine)
    }

    /// Saves each part as its own clip, in order, and drops the merged clip
    /// only once every part landed. `remove` reports whether the delete committed.
    public func split(
        _ target: UUID, store: any ClipReading, save: @Sendable (String) async -> UUID?,
        remove: @Sendable (UUID) async -> Bool
    ) async -> SplitOutcome {
        guard let (item, current) = await editableText(target, store: store),
            let pieces = item.parts?.split(current)
        else { return .refused }
        var saved: [UUID] = []
        for piece in pieces {
            guard let id = await save(piece), id != target else { return .failed(saved: saved) }
            saved.append(id)
        }
        guard await remove(target) else { return .failed(saved: saved) }
        return .split(saved)
    }

    private func editableText(
        _ target: UUID, store: any ClipReading
    ) async -> (ClipItem, String)? {
        guard let item = await editableItem(target, store: store),
            case .text(let current)? = try? await store.content(for: target)
        else { return nil }
        return (item, current)
    }

    private func mergeableText(
        _ target: UUID, store: any ClipReading
    ) async -> (ClipItem, String, MergeBase)? {
        guard let item = await editableItem(target, store: store),
            let content = try? await store.content(for: target)
        else { return nil }
        switch content {
        case .text(let current):
            return (item, current, .text(current))
        case .binary(let data, "public.rtf"):
            guard let current = RichText.plainText(ofRTF: data) else { return nil }
            return (item, current, .richText(contentHash: item.contentHash))
        case .binary, .fileReferences:
            return nil
        }
    }

    private func editableItem(_ target: UUID, store: any ClipReading) async -> ClipItem? {
        guard let item = try? await store.item(id: target), !item.isSensitive,
            !ClipSafePresentation.requiresMasking(item), item.kind.allowsTextEditing
        else { return nil }
        return item
    }

    private func write(
        _ target: UUID, expecting base: MergeBase, _ rewrite: (String, ClipParts),
        movesToTop: Bool, store: any ClipReading & ClipMerging, engine: any SyncEngine
    ) async -> Outcome {
        let (text, parts) = rewrite
        guard detector.detect(text, policy: exceptions) == nil else { return .refused }
        let kind = classifier.classify(text)
        guard kind.allowsTextEditing else { return .refused }
        let didMerge: Bool?
        switch base {
        case .text(let current):
            didMerge = try? await store.mergeClipText(
                id: target, expecting: current, text: text, parts: parts, kind: kind,
                movesToTop: movesToTop)
        case .richText(let contentHash):
            didMerge = try? await store.mergeRichClipText(
                id: target, expectingHash: contentHash, text: text, parts: parts, kind: kind,
                movesToTop: movesToTop)
        }
        guard didMerge == true, let updated = try? await store.item(id: target) else {
            return .refused
        }
        await engine.enqueue([updated])
        return .merged(updated, text: text, partCount: parts.lengths.count)
    }
}

/// Drops uploads for clips that are gone, so a late enrichment of a clip a
/// merge (or the user) already deleted cannot re-queue it behind its delete.
public struct ExistingClipsSyncEngine: SyncEngine {
    private let base: any SyncEngine
    private let store: any ClipReading

    public init(_ base: any SyncEngine, store: any ClipReading) {
        self.base = base
        self.store = store
    }

    public func start() async throws { try await base.start() }
    public func stop() async { await base.stop() }

    public func enqueue(_ items: [ClipItem]) async {
        var existing: [ClipItem] = []
        for item in items where (try? await store.item(id: item.id)) != nil {
            existing.append(item)
        }
        guard !existing.isEmpty else { return }
        await base.enqueue(existing)
    }

    public func enqueueDeletion(ids: [UUID]) async { await base.enqueueDeletion(ids: ids) }
    public func enqueue(boards: [Pinboard]) async { await base.enqueue(boards: boards) }
    public func enqueueBoardDeletion(ids: [UUID]) async {
        await base.enqueueBoardDeletion(ids: ids)
    }
}
