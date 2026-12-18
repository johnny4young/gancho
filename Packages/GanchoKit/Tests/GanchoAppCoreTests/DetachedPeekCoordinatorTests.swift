import CoreGraphics
import Foundation
import GanchoKit
import Testing

@testable import GanchoAppCore

@MainActor
@Suite("Detached peek window coordinator")
struct DetachedPeekCoordinatorTests {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "com.johnny4young.gancho.tests.detached.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    @Test("Blocks detaching while previews are hidden or when the clip is masked")
    func blocksHiddenAndSensitiveClips() {
        let normal = ClipItem(kind: .text, preview: "hello", contentHash: "normal")
        let sensitive = ClipItem(
            kind: .text, preview: "masked", contentHash: "secret", isSensitive: true)
        let coordinator = DetachedPeekCoordinator()

        #expect(DetachedPeekCoordinator.canDetach(normal, previewsHidden: false))
        #expect(!DetachedPeekCoordinator.canDetach(normal, previewsHidden: true))
        #expect(!DetachedPeekCoordinator.canDetach(sensitive, previewsHidden: false))

        #expect(coordinator.detach(normal, previewsHidden: true) == .blocked)
        #expect(coordinator.detach(sensitive, previewsHidden: false) == .blocked)
        #expect(coordinator.windows.isEmpty)
    }

    @Test("Opening a clip deduplicates subsequent detaches and preserves active state")
    func opensAndDeduplicatesByClipID() {
        let clip = ClipItem(kind: .code, preview: "let x = 1", contentHash: "code")
        let coordinator = DetachedPeekCoordinator()

        let firstSeed = DetachedPeekTransformSeed(
            pipeline: TransformPipeline(steps: [.dev(.jsonPretty)]))
        let opened = coordinator.detach(clip, seed: firstSeed, previewsHidden: false)
        guard case .opened(let initialState) = opened else {
            Issue.record("Expected .opened, got \(opened)")
            return
        }
        #expect(initialState.clipID == clip.id)
        #expect(initialState.isPinnedOnTop)
        #expect(initialState.seed == firstSeed)
        #expect(initialState.seedRevision == 1)
        #expect(coordinator.isDetached(clip.id))

        // Re-detaching with an empty seed focuses the existing window without
        // overwriting its transform state.
        let refocused = coordinator.detach(clip, previewsHidden: false)
        guard case .focusedExisting(let sameState) = refocused else {
            Issue.record("Expected .focusedExisting, got \(refocused)")
            return
        }
        #expect(sameState == initialState)
        #expect(coordinator.windows.count == 1)

        // Re-detaching with a new transform seed updates the existing window.
        let secondSeed = DetachedPeekTransformSeed(
            pipeline: TransformPipeline(steps: [.dev(.base64Encode)]))
        let updated = coordinator.detach(clip, seed: secondSeed, previewsHidden: false)
        guard case .focusedExisting(let updatedState) = updated else {
            Issue.record("Expected .focusedExisting with updated seed, got \(updated)")
            return
        }
        #expect(updatedState.seed == secondSeed)
        #expect(updatedState.seedRevision == 2)
        #expect(coordinator.windows.count == 1)
    }

    @Test("Distinct clips open separate detached windows with increasing sequences")
    func distinctClipsOpenIndependentWindows() {
        let first = ClipItem(kind: .text, preview: "first", contentHash: "first")
        let second = ClipItem(kind: .url, preview: "https://example.com", contentHash: "second")
        let coordinator = DetachedPeekCoordinator()

        guard case .opened(let state1) = coordinator.detach(first, previewsHidden: false),
            case .opened(let state2) = coordinator.detach(second, previewsHidden: false)
        else {
            Issue.record("Expected both clips to open")
            return
        }
        #expect(coordinator.windows.count == 2)
        #expect(state1.sequence == 0)
        #expect(state2.sequence == 1)

        #expect(coordinator.close(clipID: first.id))
        #expect(!coordinator.isDetached(first.id))
        #expect(coordinator.isDetached(second.id))
        #expect(coordinator.windows.count == 1)
        #expect(!coordinator.close(clipID: first.id))

        let closed = coordinator.closeAll()
        #expect(closed == [second.id])
        #expect(coordinator.windows.isEmpty)
    }

    @Test("Always-on-top toggle updates window state and persists preference")
    func alwaysOnTopTogglePersistsPreference() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let clip = ClipItem(kind: .text, preview: "note", contentHash: "note")
        let coordinator = DetachedPeekCoordinator(defaults: defaults)
        #expect(coordinator.defaultPinnedOnTop)

        coordinator.detach(clip, previewsHidden: false)
        #expect(coordinator.window(for: clip.id)?.isPinnedOnTop == true)

        #expect(coordinator.togglePinnedOnTop(for: clip.id) == false)
        #expect(coordinator.window(for: clip.id)?.isPinnedOnTop == false)
        #expect(!coordinator.defaultPinnedOnTop)
        #expect(coordinator.togglePinnedOnTop(for: UUID()) == nil)

        // A newly constructed coordinator picks up the persisted preference.
        let nextCoordinator = DetachedPeekCoordinator(defaults: defaults)
        #expect(!nextCoordinator.defaultPinnedOnTop)
        let secondClip = ClipItem(kind: .text, preview: "note 2", contentHash: "note-2")
        nextCoordinator.detach(secondClip, previewsHidden: false)
        #expect(nextCoordinator.window(for: secondClip.id)?.isPinnedOnTop == false)
        #expect(nextCoordinator.setPinnedOnTop(true, for: secondClip.id))
        #expect(nextCoordinator.window(for: secondClip.id)?.isPinnedOnTop == true)
        #expect(!nextCoordinator.setPinnedOnTop(true, for: UUID()))
    }

    @Test("Reconciling a clip closes its detached window if it becomes sensitive")
    func reconcileClosesMaskedClip() {
        let clip = ClipItem(kind: .text, preview: "token", contentHash: "token")
        let coordinator = DetachedPeekCoordinator()
        coordinator.detach(clip, previewsHidden: false)

        #expect(coordinator.reconcileClip(clip).isEmpty)
        #expect(coordinator.isDetached(clip.id))

        let masked = ClipItem(
            id: clip.id, kind: .text, preview: ClipSafePresentation.masked,
            contentHash: "token", isSensitive: true)
        #expect(coordinator.reconcileClip(masked) == [clip.id])
        #expect(!coordinator.isDetached(clip.id))

        coordinator.detach(clip, previewsHidden: false)
        #expect(coordinator.reconcileClip(id: clip.id, item: nil) == [clip.id])
        #expect(!coordinator.isDetached(clip.id))

        coordinator.detach(clip, previewsHidden: false)
        #expect(coordinator.detach(masked, previewsHidden: false) == .blocked)
        #expect(!coordinator.isDetached(clip.id))
    }

    @Test("Placement cascades multiple windows and clamps inside visible screen bounds")
    func placementCascadesAndClamps() {
        let frame = CGRect(x: 100, y: 50, width: 1200, height: 800)
        let size = CGSize(width: 460, height: 540)
        let p0 = DetachedPeekPlacement.frameOrigin(
            windowSize: size, visibleFrame: frame, cascadeIndex: 0)
        let p1 = DetachedPeekPlacement.frameOrigin(
            windowSize: size, visibleFrame: frame, cascadeIndex: 1)

        #expect(p0 != p1)
        #expect(p1.x > p0.x)
        #expect(p1.y < p0.y)

        let tightFrame = CGRect(x: 0, y: 0, width: 480, height: 550)
        let clamped = DetachedPeekPlacement.frameOrigin(
            windowSize: size, visibleFrame: tightFrame, cascadeIndex: 5)
        #expect(clamped.x >= tightFrame.minX)
        #expect(clamped.y >= tightFrame.minY)
        #expect(clamped.x + size.width <= tightFrame.maxX)
        #expect(clamped.y + size.height <= tightFrame.maxY)

        // When the window exceeds the visible height, keep the title bar on-screen.
        let shortFrame = CGRect(x: 10, y: 20, width: 400, height: 300)
        let oversized = DetachedPeekPlacement.frameOrigin(
            windowSize: size, visibleFrame: shortFrame, cascadeIndex: 0)
        #expect(oversized.x == shortFrame.minX)
        #expect(oversized.y + size.height == shortFrame.maxY)
    }

    @Test("Transform seed reports emptiness accurately across pipeline, result, and describe")
    func transformSeedEmptiness() {
        #expect(DetachedPeekTransformSeed().isEmpty)
        #expect(!DetachedPeekTransformSeed(actionResult: "42").isEmpty)
        #expect(!DetachedPeekTransformSeed(describeMode: true).isEmpty)
        #expect(
            !DetachedPeekTransformSeed(
                describedChange: DescribedChange(prompt: "short", input: "a", output: "b")
            ).isEmpty)
        #expect(
            !DetachedPeekTransformSeed(
                pipeline: TransformPipeline(steps: [.text(.trimmed)])
            ).isEmpty)
    }
}
