#if os(macOS)
    import AppKit
    import Foundation
    import Testing

    @testable import ClipboardCore

    /// Scriptable pasteboard double. Thread-safe because `readPayload()` is
    /// called from a detached task while the test mutates state from the
    /// main actor.
    final class FakePasteboard: PasteboardReading, @unchecked Sendable {
        private let lock = NSLock()
        private var changeCount = 0
        private var types: Set<String> = []
        private var payload: PasteboardCapture.Payload?
        private(set) var readCalls = 0
        private(set) var readSawMainThread: Bool?
        /// Simulates the pasteboard-privacy "Ask" stall.
        var readDelay: TimeInterval = 0
        /// When set, `currentTypes()` returns this from the SECOND call on —
        /// simulates a fast A→B swap landing between the poll-time veto and
        /// the detached read's re-check (the TOCTOU window).
        var typesOnRecheck: Set<String>?
        private var typeCalls = 0
        /// A copy that lands while the payload read is in flight.
        var writeDuringRead: (payload: PasteboardCapture.Payload, types: Set<String>)?
        /// Holds the payload read until signalled, so a test can act mid-read.
        var readGate: DispatchSemaphore?

        func currentChangeCount() -> Int {
            lock.withLock { changeCount }
        }

        func currentTypes() -> Set<String> {
            lock.withLock {
                typeCalls += 1
                if typeCalls > 1, let swapped = typesOnRecheck { return swapped }
                return types
            }
        }

        func readPayload() -> PasteboardCapture.Payload? {
            let (delay, gate) = lock.withLock {
                readCalls += 1
                readSawMainThread = Thread.isMainThread
                return (readDelay, readGate)
            }
            gate?.wait()
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            let landed = lock.withLock {
                defer { writeDuringRead = nil }
                return writeDuringRead
            }
            if let landed { write(landed.payload, types: landed.types) }
            return lock.withLock { payload }
        }

        /// A new write lands: bump the count and replace content atomically.
        func write(_ newPayload: PasteboardCapture.Payload?, types newTypes: Set<String>) {
            lock.withLock {
                changeCount += 1
                payload = newPayload
                types = newTypes
            }
        }
    }

    /// Scriptable activity source for mode-transition turns.
    final class FakeActivity: UserActivitySource, @unchecked Sendable {
        private let lock = NSLock()
        private var secondsSinceInput: TimeInterval = 0
        private var locked = false

        func secondsSinceLastUserInput() -> TimeInterval {
            lock.withLock { secondsSinceInput }
        }

        func isScreenLocked() -> Bool {
            lock.withLock { locked }
        }

        func set(secondsSinceInput: TimeInterval = 0, locked: Bool = false) {
            lock.withLock {
                self.secondsSinceInput = secondsSinceInput
                self.locked = locked
            }
        }
    }

    /// The pauses that must take effect at once, even mid-read.
    enum CapturePause: CaseIterable, Sendable {
        case screenShare
        case privateMode

        @MainActor
        func engage(on monitor: MacPasteboardMonitor) {
            switch self {
            case .screenShare: monitor.pausedForScreenShare = true
            case .privateMode: monitor.preferences.isPrivateModePaused = true
            }
        }
    }

    @MainActor
    private func makeMonitor(
        pasteboard: FakePasteboard, activity: FakeActivity = FakeActivity()
    ) -> MacPasteboardMonitor {
        MacPasteboardMonitor(reader: pasteboard, activity: activity)
    }

    /// Drives poll turns until a capture arrives (or the attempt budget runs
    /// out — coalesced reads need a few turns to surface).
    @MainActor
    private func waitForCaptures(
        _ monitor: MacPasteboardMonitor, into captures: () -> [PasteboardCapture],
        count: Int = 1, attempts: Int = 200
    ) async {
        for _ in 0..<attempts where captures().count < count {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @Suite("MacPasteboardMonitor — capture pipeline")
    @MainActor
    struct MacPasteboardMonitorTests {

        @Test("A pasteboard change delivers a text capture")
        func capturesText() async {
            let pasteboard = FakePasteboard()
            let monitor = makeMonitor(pasteboard: pasteboard)
            var captures: [PasteboardCapture] = []
            monitor.onCapture = { captures.append($0) }

            pasteboard.write(.text("hello"), types: ["public.utf8-plain-text"])
            monitor.pollOnce()
            await waitForCaptures(monitor) { captures }

            #expect(captures.map(\.textRepresentation) == ["hello"])
        }

        @Test("Unchanged changeCount never reads")
        func noChangeNoRead() async {
            let pasteboard = FakePasteboard()
            let monitor = makeMonitor(pasteboard: pasteboard)
            monitor.onCapture = { _ in }

            monitor.pollOnce()
            monitor.pollOnce()
            await monitor.drainPendingRead()

            #expect(pasteboard.readCalls == 0)
        }

        @Test(
            "Sensitive types veto capture BEFORE any content read",
            arguments: [
                SensitivePasteboardTypes.concealed,
                SensitivePasteboardTypes.transient,
                SensitivePasteboardTypes.autoGenerated
            ])
        func sensitiveVetoBeforeRead(vetoType: String) async {
            let pasteboard = FakePasteboard()
            let monitor = makeMonitor(pasteboard: pasteboard)
            var captures: [PasteboardCapture] = []
            monitor.onCapture = { captures.append($0) }

            pasteboard.write(.text("hunter2"), types: ["public.utf8-plain-text", vetoType])
            monitor.pollOnce()
            await monitor.drainPendingRead()

            #expect(captures.isEmpty)
            #expect(pasteboard.readCalls == 0, "veto must run before the read")
        }

        @Test("A sensitive type swapped in after the poll-time veto still blocks the read")
        func sensitiveVetoRecheckedAtReadTime() async {
            let pasteboard = FakePasteboard()
            let monitor = makeMonitor(pasteboard: pasteboard)
            var captures: [PasteboardCapture] = []
            monitor.onCapture = { captures.append($0) }

            // Clean types at poll time; a concealed marker by the time the
            // detached read re-checks — a fast A→B swap in the TOCTOU window.
            pasteboard.write(.text("swapped-in secret"), types: ["public.utf8-plain-text"])
            pasteboard.typesOnRecheck = [
                "public.utf8-plain-text", SensitivePasteboardTypes.concealed
            ]
            monitor.pollOnce()
            await monitor.drainPendingRead()

            #expect(captures.isEmpty)
            #expect(pasteboard.readCalls == 0, "the re-check must run before the payload read")
        }

        @Test("A copy that lands during the read is not stored under the earlier change")
        func changeDuringReadIsDropped() async {
            let pasteboard = FakePasteboard()
            let monitor = makeMonitor(pasteboard: pasteboard)
            var captures: [PasteboardCapture] = []
            monitor.onCapture = { captures.append($0) }

            pasteboard.write(.text("first"), types: ["public.utf8-plain-text"])
            pasteboard.writeDuringRead = (.text("second"), ["public.utf8-plain-text"])
            monitor.pollOnce()
            await monitor.drainPendingRead()
            #expect(captures.isEmpty, "the newer copy must wait for its own poll")

            monitor.pollOnce()
            await monitor.drainPendingRead()
            #expect(captures.map(\.textRepresentation) == ["second"])
        }

        @Test("Our own self-write marker is never re-captured")
        func selfWriteSkipped() async {
            let pasteboard = FakePasteboard()
            let monitor = makeMonitor(pasteboard: pasteboard)
            var captures: [PasteboardCapture] = []
            monitor.onCapture = { captures.append($0) }

            pasteboard.write(
                .text("from gancho"),
                types: [
                    "public.utf8-plain-text",
                    MacPasteboardMonitor.selfWriteMarker.rawValue
                ])
            monitor.pollOnce()
            await monitor.drainPendingRead()

            #expect(captures.isEmpty)
            #expect(pasteboard.readCalls == 0)
        }

        @Test("Universal Clipboard items carry the badge instead of a veto")
        func remoteClipboardBadge() async {
            let pasteboard = FakePasteboard()
            let monitor = makeMonitor(pasteboard: pasteboard)
            var captures: [PasteboardCapture] = []
            monitor.onCapture = { captures.append($0) }

            pasteboard.write(
                .text("from the iPhone"),
                types: [
                    "public.utf8-plain-text",
                    SensitivePasteboardTypes.remoteClipboard
                ])
            monitor.pollOnce()
            await waitForCaptures(monitor) { captures }

            #expect(captures.count == 1)
            #expect(captures.first?.isFromUniversalClipboard == true)
        }

        @Test(
            "Rich payloads come through unchanged",
            arguments: [
                PasteboardCapture.Payload.image(
                    data: Data([1, 2, 3]), typeIdentifier: "public.png"),
                .richText(rtf: Data([0x7B]), plainText: "rich"),
                .html(source: "<b>hi</b>", plainText: "hi"),
                .fileReferences([URL(fileURLWithPath: "/tmp/a.txt")])
            ])
        func richPayloads(payload: PasteboardCapture.Payload) async {
            let pasteboard = FakePasteboard()
            let monitor = makeMonitor(pasteboard: pasteboard)
            var captures: [PasteboardCapture] = []
            monitor.onCapture = { captures.append($0) }

            pasteboard.write(payload, types: ["anything"])
            monitor.pollOnce()
            await waitForCaptures(monitor) { captures }

            #expect(captures.map(\.payload) == [payload])
        }

        @Test("The content read never runs on the main thread")
        func readRunsOffMain() async {
            let pasteboard = FakePasteboard()
            let monitor = makeMonitor(pasteboard: pasteboard)
            var captures: [PasteboardCapture] = []
            monitor.onCapture = { captures.append($0) }

            pasteboard.write(.text("x"), types: ["public.utf8-plain-text"])
            monitor.pollOnce()
            await waitForCaptures(monitor) { captures }

            #expect(pasteboard.readSawMainThread == false)
        }

        @Test("A slow (Ask-stalled) read does not block the main actor")
        func slowReadKeepsMainResponsive() async {
            let pasteboard = FakePasteboard()
            // A non-trivial read delay so the payload read is unmistakably
            // scheduled asynchronously — pollOnce must return before it
            // finishes. Non-blocking is proven DETERMINISTICALLY (the read ran
            // off the main thread) rather than by timing the main-actor hop: a
            // wall-clock ceiling flakes on a loaded, coverage-instrumented CI
            // runner, since the read's Thread.sleep parks a cooperative-pool
            // thread and hop-resumption jitter can exceed any fixed ceiling.
            pasteboard.readDelay = 1.0
            let monitor = makeMonitor(pasteboard: pasteboard)
            var captures: [PasteboardCapture] = []
            monitor.onCapture = { captures.append($0) }

            pasteboard.write(.text("slow"), types: ["public.utf8-plain-text"])
            monitor.pollOnce()
            await waitForCaptures(monitor, into: { captures }, attempts: 1000)
            #expect(captures.count == 1)
            // The content read never runs on the main thread — the mechanism by
            // which a slow read cannot block the main actor.
            #expect(pasteboard.readSawMainThread == false)
        }

        @Test("A burst of changes coalesces to the latest content")
        func burstCoalesces() async {
            let pasteboard = FakePasteboard()
            pasteboard.readDelay = 0.2
            let monitor = makeMonitor(pasteboard: pasteboard)
            var captures: [PasteboardCapture] = []
            monitor.onCapture = { captures.append($0) }

            pasteboard.write(.text("first"), types: ["public.utf8-plain-text"])
            monitor.pollOnce()
            pasteboard.write(.text("second"), types: ["public.utf8-plain-text"])
            monitor.pollOnce()

            await waitForCaptures(monitor) { captures }
            try? await Task.sleep(for: .milliseconds(300))

            #expect(captures.map(\.textRepresentation) == ["second"])
        }

        @Test(
            "A read in flight when capture pauses is never delivered",
            arguments: CapturePause.allCases)
        func pauseDropsInFlightRead(pause: CapturePause) async {
            let pasteboard = FakePasteboard()
            let gate = DispatchSemaphore(value: 0)
            pasteboard.readGate = gate
            let monitor = makeMonitor(pasteboard: pasteboard)
            var captures: [PasteboardCapture] = []
            monitor.onCapture = { captures.append($0) }

            pasteboard.write(.text("copied as the pause starts"), types: ["public.utf8-plain-text"])
            monitor.pollOnce()
            for _ in 0..<500 where pasteboard.readCalls == 0 {
                try? await Task.sleep(for: .milliseconds(10))
            }
            #expect(pasteboard.readCalls == 1, "the read must be in flight")

            pause.engage(on: monitor)
            gate.signal()
            await monitor.drainPendingRead()

            #expect(captures.isEmpty)
        }

        @Test("Each pause start is counted once; ends and other settings are not")
        func pausesStartedCountsStarts() {
            let monitor = makeMonitor(pasteboard: FakePasteboard())
            for pause in CapturePause.allCases { pause.engage(on: monitor) }
            monitor.pausedForScreenShare = true
            monitor.preferences.captureImages.toggle()
            #expect(monitor.pausesStarted == 2)

            monitor.pausedForScreenShare = false
            monitor.preferences.isPrivateModePaused = false
            #expect(monitor.pausesStarted == 2)

            CapturePause.screenShare.engage(on: monitor)
            #expect(monitor.pausesStarted == 3)
        }

        @Test("Paused mode skips polling entirely; unlock resumes capture")
        func pausedSkipsPolling() async {
            let pasteboard = FakePasteboard()
            let activity = FakeActivity()
            let monitor = makeMonitor(pasteboard: pasteboard, activity: activity)
            var captures: [PasteboardCapture] = []
            monitor.onCapture = { captures.append($0) }

            activity.set(locked: true)
            pasteboard.write(.text("while locked"), types: ["public.utf8-plain-text"])
            _ = monitor.tick()
            await monitor.drainPendingRead()
            #expect(captures.isEmpty)
            #expect(pasteboard.readCalls == 0)

            // Locked-screen copies are discarded by privacy policy
            // (ProductionMonitorTests covers it); a fresh copy after unlock
            // captures normally.
            activity.set(locked: false)
            _ = monitor.tick()
            pasteboard.write(.text("after unlock"), types: ["public.utf8-plain-text"])
            _ = monitor.tick()
            await waitForCaptures(monitor) { captures }
            #expect(captures.map(\.textRepresentation) == ["after unlock"])
        }

        @Test("Status and the one-shot skip report each change once, not every turn")
        func stateChangesAreReportedOnce() {
            let pasteboard = FakePasteboard()
            let activity = FakeActivity()
            let monitor = makeMonitor(pasteboard: pasteboard, activity: activity)
            var reported: [String] = []
            monitor.onStateChange = {
                reported.append("\(monitor.status)\(monitor.isIgnoringNextCopy ? " skip" : "")")
            }

            activity.set(locked: true)
            for _ in 0..<3 { _ = monitor.tick() }
            activity.set(locked: false)
            for _ in 0..<3 { _ = monitor.tick() }
            #expect(reported == ["pausedByScreenLock", "running"])

            monitor.ignoreNextCopy()
            pasteboard.write(.text("skipped"), types: ["public.utf8-plain-text"])
            _ = monitor.tick()
            _ = monitor.tick()
            #expect(reported == ["pausedByScreenLock", "running", "running skip", "running"])
        }

        @Test("Sustained churn neither drops deliveries nor accumulates state")
        func sustainedChurn() async {
            let pasteboard = FakePasteboard()
            let monitor = makeMonitor(pasteboard: pasteboard)
            var captures: [PasteboardCapture] = []
            monitor.onCapture = { captures.append($0) }

            for round in 0..<500 {
                pasteboard.write(.text("clip \(round)"), types: ["public.utf8-plain-text"])
                monitor.pollOnce()
                await waitForCaptures(monitor, into: { captures }, count: round + 1)
                #expect(captures.last?.textRepresentation == "clip \(round)")
            }
            #expect(captures.count == 500)
            #expect(pasteboard.readCalls == 500)
        }

        @Test("A capture carries its change count, and merging bursts the poll")
        func changeStampAndBurst() async {
            let pasteboard = FakePasteboard()
            let monitor = makeMonitor(pasteboard: pasteboard)
            var captures: [PasteboardCapture] = []
            monitor.onCapture = { captures.append($0) }

            pasteboard.write(.text("one"), types: ["public.utf8-plain-text"])
            monitor.pollOnce()
            await waitForCaptures(monitor) { captures }
            pasteboard.write(.text("x"), types: ["public.utf8-plain-text"])
            pasteboard.write(.text("two"), types: ["public.utf8-plain-text"])
            monitor.pollOnce()
            await waitForCaptures(monitor, into: { captures }, count: 2)

            #expect(captures.map { $0.change?.count } == [1, 3])

            pasteboard.write(.text("three"), types: ["public.utf8-plain-text"])
            #expect(monitor.tick() == monitor.policy.activeInterval, "off: no burst")
            monitor.preferences.mergeDoubleCopies = true
            pasteboard.write(.text("four"), types: ["public.utf8-plain-text"])
            #expect(monitor.tick() == monitor.policy.burstInterval)
            await monitor.drainPendingRead()
        }

        @Test(
            "recheckAccess never overwrites .stopped or restarts capture after stop() under denial")
        func recheckAccessIgnoredWhileStopped() {
            final class MutablePolicy: PasteboardAccessPolicy, @unchecked Sendable {
                private let lock = NSLock()
                private var verdict: PasteboardAccessVerdict
                init(_ verdict: PasteboardAccessVerdict) { self.verdict = verdict }
                func set(_ value: PasteboardAccessVerdict) { lock.withLock { verdict = value } }
                func currentVerdict() -> PasteboardAccessVerdict { lock.withLock { verdict } }
            }

            let policy = MutablePolicy(.denied)
            let monitor = MacPasteboardMonitor(
                reader: FakePasteboard(),
                activity: FakeActivity(),
                accessPolicy: policy)
            monitor.start()
            #expect(monitor.status == .deniedByPrivacySettings)

            monitor.stop()
            #expect(monitor.status == .stopped)

            monitor.recheckAccess()
            #expect(monitor.status == .stopped)

            policy.set(.allowed)
            monitor.recheckAccess()
            #expect(monitor.status == .stopped)
        }

        @Test("Access granted while denied at launch resumes capture when the app activates")
        func activationResumesDeniedCapture() async {
            final class MutablePolicy: PasteboardAccessPolicy, @unchecked Sendable {
                private let lock = NSLock()
                private var verdict: PasteboardAccessVerdict
                init(_ verdict: PasteboardAccessVerdict) { self.verdict = verdict }
                func set(_ value: PasteboardAccessVerdict) { lock.withLock { verdict = value } }
                func currentVerdict() -> PasteboardAccessVerdict { lock.withLock { verdict } }
            }

            let policy = MutablePolicy(.denied)
            let center = NotificationCenter()
            let monitor = MacPasteboardMonitor(
                reader: FakePasteboard(), activity: FakeActivity(), accessPolicy: policy)
            monitor.recheckAccessOnActivation(center: center)
            monitor.start()
            #expect(monitor.status == .deniedByPrivacySettings)

            policy.set(.allowed)
            center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
            for _ in 0..<50 where monitor.status != .running {
                try? await Task.sleep(for: .milliseconds(10))
            }
            #expect(monitor.status == .running)
            monitor.stop()
        }
    }

#endif
