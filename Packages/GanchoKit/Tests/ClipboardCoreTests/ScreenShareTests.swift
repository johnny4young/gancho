#if os(macOS)
    import Foundation
    import Testing

    @testable import ClipboardCore

    @Suite("Screen-share auto-pause")
    @MainActor
    struct ScreenShareTests {
        @Test("Detector flags known share helpers, ignores idle conferencing apps")
        func detectorHeuristics() {
            let sharing = ScreenShareDetector(runningProcessNames: {
                ["Finder", "zoom.us", "CptHost"]
            })
            #expect(sharing.sharingAppName() == "Zoom")

            let idle = ScreenShareDetector(runningProcessNames: {
                ["Finder", "zoom.us", "Microsoft Teams"]
            })
            #expect(idle.sharingAppName() == nil, "an OPEN conferencing app is not a share")
        }

        @Test("The detector names the app that is sharing")
        func sharingAppName() {
            #expect(
                ScreenShareDetector(runningProcessNames: { ["CptHost"] }).sharingAppName() == "Zoom"
            )
            #expect(
                ScreenShareDetector(runningProcessNames: { ["ScreenSharingAgent"] })
                    .sharingAppName() == "Screen Sharing")
            #expect(
                ScreenShareDetector(runningProcessNames: { ["zoom.us"] }).sharingAppName() == nil)
        }

        @Test("Share pause stops capture and never backfills on resume")
        func sharePauseNoBackfill() async {
            let pasteboard = FakePasteboard()
            let monitor = MacPasteboardMonitor(
                reader: pasteboard, activity: FakeActivity(), frontmostApp: { nil })
            var captures: [PasteboardCapture] = []
            monitor.onCapture = { captures.append($0) }

            monitor.pausedForScreenShare = true
            _ = monitor.tick()
            #expect(monitor.status == .pausedByScreenShare)

            pasteboard.write(.text("visible to the meeting"), types: ["public.utf8-plain-text"])
            _ = monitor.tick()
            await monitor.drainPendingRead()
            #expect(captures.isEmpty)
            #expect(pasteboard.readCalls == 0)

            monitor.pausedForScreenShare = false
            _ = monitor.tick()
            await monitor.drainPendingRead()
            #expect(captures.isEmpty, "share-time copies must never backfill")
            #expect(monitor.status == .running)
        }

        @Test("A share that starts and ends between two turns never backfills")
        func shareBetweenTurnsNoBackfill() async {
            let pasteboard = FakePasteboard()
            let monitor = MacPasteboardMonitor(
                reader: pasteboard, activity: FakeActivity(), frontmostApp: { nil })
            var captures: [PasteboardCapture] = []
            monitor.onCapture = { captures.append($0) }
            _ = monitor.tick()

            monitor.pausedForScreenShare = true
            pasteboard.write(.text("visible to the meeting"), types: ["public.utf8-plain-text"])
            monitor.pausedForScreenShare = false
            _ = monitor.tick()
            await monitor.drainPendingRead()

            #expect(captures.isEmpty, "share-time copies must never backfill")
            #expect(pasteboard.readCalls == 0)
        }

        @Test("A copy made after a share ends, before the next turn, is captured")
        func copyAfterShareEndsIsCaptured() async {
            let pasteboard = FakePasteboard()
            let monitor = MacPasteboardMonitor(
                reader: pasteboard, activity: FakeActivity(), frontmostApp: { nil })
            var captures: [PasteboardCapture] = []
            monitor.onCapture = { captures.append($0) }
            _ = monitor.tick()

            monitor.pausedForScreenShare = true
            pasteboard.write(.text("visible to the meeting"), types: ["public.utf8-plain-text"])
            monitor.pausedForScreenShare = false
            pasteboard.write(.text("after the meeting"), types: ["public.utf8-plain-text"])
            _ = monitor.tick()
            await monitor.drainPendingRead()

            #expect(captures.map(\.textRepresentation) == ["after the meeting"])
        }

        @Test("A share ending in Private Mode still lets Private Mode count the copy")
        func shareEndingInPrivateModeKeepsCopyCount() {
            let pasteboard = FakePasteboard()
            let monitor = MacPasteboardMonitor(
                reader: pasteboard, activity: FakeActivity(), frontmostApp: { nil })
            var privateCopies = 0
            monitor.onPrivateModeCopy = { privateCopies += 1 }
            _ = monitor.tick()

            monitor.preferences.isPrivateModePaused = true
            monitor.pausedForScreenShare = true
            pasteboard.write(.text("private"), types: ["public.utf8-plain-text"])
            monitor.pausedForScreenShare = false
            _ = monitor.tick()

            #expect(privateCopies == 1)
        }

        @Test("Leaving Private Mode during a share keeps the share's resync")
        func privateModeOffDuringShareNoBackfill() async {
            let pasteboard = FakePasteboard()
            let monitor = MacPasteboardMonitor(
                reader: pasteboard, activity: FakeActivity(), frontmostApp: { nil })
            var captures: [PasteboardCapture] = []
            monitor.onCapture = { captures.append($0) }
            _ = monitor.tick()

            monitor.preferences.isPrivateModePaused = true
            monitor.pausedForScreenShare = true
            monitor.preferences.isPrivateModePaused = false
            pasteboard.write(.text("visible to the meeting"), types: ["public.utf8-plain-text"])
            monitor.pausedForScreenShare = false
            _ = monitor.tick()
            await monitor.drainPendingRead()

            #expect(captures.isEmpty, "share-time copies must never backfill")
        }
    }
#endif
