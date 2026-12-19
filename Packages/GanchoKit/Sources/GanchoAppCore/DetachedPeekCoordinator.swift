import CoreGraphics
import Foundation
import GanchoKit
import Observation

/// One change described in words and its result.
public struct DescribedChange: Equatable, Sendable {
    public let prompt: String
    public let input: String
    public let output: String

    public init(prompt: String, input: String, output: String) {
        self.prompt = prompt
        self.input = input
        self.output = output
    }
}

/// Active transform state transferred when detaching a clip peek into its own window.
public struct DetachedPeekTransformSeed: Equatable, Sendable {
    public var pipeline: TransformPipeline
    public var actionResult: String?
    public var describeMode: Bool
    public var describedChange: DescribedChange?

    public init(
        pipeline: TransformPipeline = TransformPipeline(),
        actionResult: String? = nil,
        describeMode: Bool = false,
        describedChange: DescribedChange? = nil
    ) {
        self.pipeline = pipeline
        self.actionResult = actionResult
        self.describeMode = describeMode
        self.describedChange = describedChange
    }

    public var isEmpty: Bool {
        pipeline.isEmpty && actionResult == nil && !describeMode && describedChange == nil
    }
}

/// A clip's text and its transform state: everything a detached window would show.
public struct DetachedPeekContent: Equatable, Sendable {
    public var text: String
    public var seed: DetachedPeekTransformSeed

    public init(text: String, seed: DetachedPeekTransformSeed = DetachedPeekTransformSeed()) {
        self.text = text
        self.seed = seed
    }

    /// The texts the secret gate must clear, including the pipeline output on
    /// screen, which a failing chain keeps from its last valid step.
    public var revealedTexts: [String] {
        var texts = [text]
        let shown = seed.pipeline.evaluate(on: text).lastValidOutput
        if !seed.pipeline.isEmpty, shown != text { texts.append(shown) }
        if let actionResult = seed.actionResult { texts.append(actionResult) }
        if let describedChange = seed.describedChange { texts.append(describedChange.output) }
        return texts
    }
}

/// State tracked for a single detached floating peek window.
public struct DetachedPeekWindowState: Identifiable, Equatable, Sendable {
    public var id: UUID { clipID }
    public let clipID: UUID
    public var isPinnedOnTop: Bool
    public var seed: DetachedPeekTransformSeed
    public var seedRevision: UInt64
    public let sequence: UInt64

    public init(
        clipID: UUID,
        isPinnedOnTop: Bool,
        seed: DetachedPeekTransformSeed = DetachedPeekTransformSeed(),
        seedRevision: UInt64 = 0,
        sequence: UInt64 = 0
    ) {
        self.clipID = clipID
        self.isPinnedOnTop = isPinnedOnTop
        self.seed = seed
        self.seedRevision = seedRevision
        self.sequence = sequence
    }
}

/// Pure screen placement for detached floating windows so consecutive pop-outs
/// cascade cleanly inside the visible display frame.
public enum DetachedPeekPlacement {
    private static let cascadeOffset: CGFloat = 26
    private static let cascadeSlots = 6

    public static func frameOrigin(
        windowSize: CGSize,
        visibleFrame: CGRect,
        cascadeIndex: UInt64
    ) -> CGPoint {
        let slot = CGFloat(cascadeIndex % UInt64(cascadeSlots))
        let centeredSlot = slot - CGFloat(cascadeSlots - 1) / 2
        let rawX = visibleFrame.midX - windowSize.width / 2 + centeredSlot * cascadeOffset
        let rawY = visibleFrame.midY - windowSize.height / 2 - centeredSlot * cascadeOffset

        let minX = visibleFrame.minX
        let maxX = visibleFrame.maxX - windowSize.width
        let minY = visibleFrame.minY
        let maxY = visibleFrame.maxY - windowSize.height

        let clampedX = maxX >= minX ? min(max(rawX, minX), maxX) : minX
        let clampedY = maxY >= minY ? min(max(rawY, minY), maxY) : maxY

        return CGPoint(x: clampedX, y: clampedY)
    }
}

/// Owns the lifecycle and deduplication rules for detached floating clip windows.
///
/// Keyed by clip id so re-detaching an already open clip focuses its existing
/// window instead of spawning duplicates.
@MainActor @Observable public final class DetachedPeekCoordinator {
    nonisolated public static let pinnedOnTopPreferenceKey = "detached-peek-pinned-on-top"

    public enum DetachOutcome: Equatable, Sendable {
        case blocked
        case opened(DetachedPeekWindowState)
        case focusedExisting(DetachedPeekWindowState)
    }

    public private(set) var windows: [DetachedPeekWindowState] = []
    public var defaultPinnedOnTop: Bool {
        didSet { defaults?.set(defaultPinnedOnTop, forKey: Self.pinnedOnTopPreferenceKey) }
    }

    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private var nextSequence: UInt64 = 0

    public init(defaults: UserDefaults? = nil, defaultPinnedOnTop: Bool = true) {
        self.defaults = defaults
        if let defaults, defaults.object(forKey: Self.pinnedOnTopPreferenceKey) != nil {
            self.defaultPinnedOnTop = defaults.bool(forKey: Self.pinnedOnTopPreferenceKey)
        } else {
            self.defaultPinnedOnTop = defaultPinnedOnTop
        }
    }

    /// Masked secrets and Private Mode / unrevealed screen share never leave the
    /// ephemeral panel for a persistent window.
    nonisolated public static func canDetach(_ item: ClipItem, previewsHidden: Bool) -> Bool {
        !previewsHidden && !ClipSafePresentation.requiresMasking(item)
    }

    public func window(for clipID: UUID) -> DetachedPeekWindowState? {
        windows.first { $0.clipID == clipID }
    }

    public func isDetached(_ clipID: UUID) -> Bool {
        windows.contains { $0.clipID == clipID }
    }

    @discardableResult
    public func detach(
        _ item: ClipItem,
        seed: DetachedPeekTransformSeed = DetachedPeekTransformSeed(),
        previewsHidden: Bool
    ) -> DetachOutcome {
        guard Self.canDetach(item, previewsHidden: previewsHidden) else {
            if ClipSafePresentation.requiresMasking(item) {
                close(clipID: item.id)
            }
            return .blocked
        }

        if let index = windows.firstIndex(where: { $0.clipID == item.id }) {
            // Preserve in-progress detached edits unless the caller explicitly
            // detached an active transform session.
            if !seed.isEmpty {
                windows[index].seed = seed
                windows[index].seedRevision &+= 1
            }
            return .focusedExisting(windows[index])
        }

        let sequence = nextSequence
        nextSequence &+= 1
        let state = DetachedPeekWindowState(
            clipID: item.id,
            isPinnedOnTop: defaultPinnedOnTop,
            seed: seed,
            seedRevision: seed.isEmpty ? 0 : 1,
            sequence: sequence)
        windows.append(state)
        return .opened(state)
    }

    /// Drops a seed once its window applied it, so a rebuilt peek starts clean
    /// and transformed text does not outlive the session that made it.
    public func consumeSeed(for clipID: UUID) {
        guard let index = windows.firstIndex(where: { $0.clipID == clipID }),
            !windows[index].seed.isEmpty
        else { return }
        windows[index].seed = DetachedPeekTransformSeed()
    }

    @discardableResult
    public func togglePinnedOnTop(for clipID: UUID) -> Bool? {
        guard let index = windows.firstIndex(where: { $0.clipID == clipID }) else {
            return nil
        }
        let next = !windows[index].isPinnedOnTop
        windows[index].isPinnedOnTop = next
        defaultPinnedOnTop = next
        return next
    }

    @discardableResult
    public func close(clipID: UUID) -> Bool {
        guard let index = windows.firstIndex(where: { $0.clipID == clipID }) else {
            return false
        }
        windows.remove(at: index)
        return true
    }
}
