#if os(macOS)
    import AppKit
    import Foundation
    import Testing

    @testable import ClipboardCore

    @Suite("Pasteboard access policy and consent-wait state", .serialized)
    struct PasteboardAccessPolicyTests {
        @available(macOS 15.4, *)
        @Test("SystemPasteboardAccessPolicy maps every NSPasteboard.AccessBehavior case")
        func systemPolicyMapsAccessBehavior() throws {
            let unknown = try #require(NSPasteboard.AccessBehavior(rawValue: 999))

            #expect(SystemPasteboardAccessPolicy.verdict(for: .alwaysAllow) == .allowed)
            #expect(SystemPasteboardAccessPolicy.verdict(for: .default) == .allowed)
            #expect(SystemPasteboardAccessPolicy.verdict(for: .ask) == .ask)
            #expect(SystemPasteboardAccessPolicy.verdict(for: .alwaysDeny) == .denied)
            #expect(SystemPasteboardAccessPolicy.verdict(for: unknown) == .allowed)
            #expect(
                SystemPasteboardAccessPolicy().currentVerdict()
                    == SystemPasteboardAccessPolicy.verdict(
                        for: NSPasteboard.general.accessBehavior))
        }

        @MainActor
        @Test("MacPasteboardMonitor.currentAccessVerdict delegates to its injected policy")
        func monitorCurrentAccessVerdictDelegatesToPolicy() {
            let policy = MutableAccessPolicy(.allowed)
            let monitor = monitor(reading: BlockingFakePasteboard(gate: AsyncGate()), under: policy)

            #expect(monitor.currentAccessVerdict == .allowed)

            policy.set(.ask)
            #expect(monitor.currentAccessVerdict == .ask)

            policy.set(.denied)
            #expect(monitor.currentAccessVerdict == .denied)
        }

        @MainActor
        @Test("Sustained .ask read publishes waitingForSystemConsent without stopping capture")
        func sustainedAskReadPublishesConsentWaitAndRecovers() async throws {
            let gate = AsyncGate()
            let reader = BlockingFakePasteboard(gate: gate)
            let policy = MutableAccessPolicy(.ask)
            let monitor = MacPasteboardMonitor(
                reader: reader,
                activity: IdleActivitySource(),
                accessPolicy: policy,
                consentWaitThreshold: .milliseconds(25),
                frontmostApp: { "com.apple.TextEdit" })

            var captured: [PasteboardCapture] = []
            monitor.onCapture = { captured.append($0) }

            monitor.start()
            defer {
                gate.open()
                monitor.stop()
            }
            #expect(monitor.status == .running)

            // Trigger a pasteboard change whose off-main read blocks on the gate.
            reader.post(text: "delayed copy")
            _ = monitor.tick()

            // Wait past the consent threshold; monitor must surface waitingForSystemConsent.
            try await waitUntil {
                reader.readAttempts == 1 && monitor.status == .waitingForSystemConsent
            }
            #expect(monitor.status == .waitingForSystemConsent)

            // Another tick during the stall preserves waitingForSystemConsent and keeps running.
            _ = monitor.tick()
            #expect(monitor.status == .waitingForSystemConsent)

            // Release the blocked read; capture delivers the item and status returns to .running.
            gate.open()
            try await waitUntil { monitor.status == .running && captured.count == 1 }
            #expect(monitor.status == .running)
            #expect(captured.count == 1)
            #expect(captured.first?.payload == .text("delayed copy"))
        }

        @MainActor
        @Test("Slow read under .allowed does not publish waitingForSystemConsent")
        func slowReadUnderAllowedStaysRunning() async throws {
            let gate = AsyncGate()
            let reader = BlockingFakePasteboard(gate: gate)
            let monitor = MacPasteboardMonitor(
                reader: reader,
                activity: IdleActivitySource(),
                accessPolicy: MutableAccessPolicy(.allowed),
                consentWaitThreshold: .milliseconds(20),
                frontmostApp: { "com.apple.TextEdit" })

            monitor.start()
            defer {
                gate.open()
                monitor.stop()
            }
            reader.post(text: "allowed copy")
            _ = monitor.tick()

            try await waitUntil { reader.readAttempts == 1 }
            try await Task.sleep(for: .milliseconds(60))
            #expect(monitor.status == .running)
        }

        @MainActor
        @Test("recheckAccess clears pre-threshold consent timer and transitions denied reads")
        func recheckAccessClearsArmedTimerAndHandlesDenial() async throws {
            let gate = AsyncGate()
            let reader = BlockingFakePasteboard(gate: gate)
            let policy = MutableAccessPolicy(.ask)
            let monitor = MacPasteboardMonitor(
                reader: reader,
                activity: IdleActivitySource(),
                accessPolicy: policy,
                consentWaitThreshold: .milliseconds(60),
                frontmostApp: { "com.apple.TextEdit" })

            monitor.start()
            defer {
                gate.open()
                monitor.stop()
            }

            // Start a slow .ask read, then grant permission BEFORE threshold elapses.
            reader.post(text: "first")
            _ = monitor.tick()
            policy.set(.allowed)
            monitor.recheckAccess()
            try await waitUntil { reader.readAttempts == 1 }
            try await Task.sleep(for: .milliseconds(90))
            #expect(monitor.status == .running)
            gate.open()
            await monitor.drainPendingRead()

            // Now deny during an .ask read that returns nil; status must become denied.
            let denyGate = AsyncGate()
            let nilReader = BlockingFakePasteboard(gate: denyGate, returnNil: true)
            let denyPolicy = MutableAccessPolicy(.ask)
            let denyMonitor = MacPasteboardMonitor(
                reader: nilReader,
                activity: IdleActivitySource(),
                accessPolicy: denyPolicy,
                consentWaitThreshold: .milliseconds(20),
                frontmostApp: { "com.apple.TextEdit" })
            denyMonitor.start()
            defer {
                denyGate.open()
                denyMonitor.stop()
            }
            nilReader.post(text: "blocked")
            _ = denyMonitor.tick()
            try await waitUntil {
                nilReader.readAttempts == 1 && denyMonitor.status == .waitingForSystemConsent
            }

            denyPolicy.set(.denied)
            denyGate.open()
            try await waitUntil { denyMonitor.status == .deniedByPrivacySettings }
            #expect(denyMonitor.status == .deniedByPrivacySettings)

            // Re-enabling after denial must start cleanly in .running, not stale waiting.
            denyPolicy.set(.allowed)
            denyMonitor.recheckAccess()
            #expect(denyMonitor.status == .running)
        }

        @MainActor
        @Test("Pausing during a stalled .ask read cancels capture delivery when unblocked")
        func pauseDuringStalledAskDropsDelivery() async throws {
            let gate = AsyncGate()
            let reader = BlockingFakePasteboard(gate: gate)
            let monitor = MacPasteboardMonitor(
                reader: reader,
                activity: IdleActivitySource(),
                accessPolicy: MutableAccessPolicy(.ask),
                consentWaitThreshold: .milliseconds(20),
                frontmostApp: { "com.apple.TextEdit" })
            var captured: [PasteboardCapture] = []
            monitor.onCapture = { captured.append($0) }

            monitor.start()
            defer {
                gate.open()
                monitor.stop()
            }
            reader.post(text: "secret while stalling")
            _ = monitor.tick()
            try await waitUntil {
                reader.readAttempts == 1 && monitor.status == .waitingForSystemConsent
            }

            monitor.preferences.isPrivateModePaused = true
            _ = monitor.tick()
            #expect(monitor.status == .pausedByUser)

            gate.open()
            try await waitUntil { reader.completedReads == 1 }
            await monitor.drainPendingRead()
            #expect(captured.isEmpty)
        }

        @MainActor
        @Test("A pause that starts and ends between ticks keeps capturing afterwards")
        func briefPauseDuringStalledAskRecovers() async throws {
            let gate = AsyncGate()
            let reader = BlockingFakePasteboard(gate: gate)
            let monitor = MacPasteboardMonitor(
                reader: reader,
                activity: IdleActivitySource(),
                accessPolicy: MutableAccessPolicy(.ask),
                consentWaitThreshold: .milliseconds(20),
                frontmostApp: { "com.apple.TextEdit" })
            var captured: [PasteboardCapture] = []
            monitor.onCapture = { captured.append($0) }

            monitor.start()
            defer {
                gate.open()
                monitor.stop()
            }
            reader.post(text: "before")
            _ = monitor.tick()
            try await waitUntil { reader.readAttempts == 1 }
            monitor.preferences.isPrivateModePaused = true
            monitor.preferences.isPrivateModePaused = false

            gate.open()
            try await waitUntil { reader.completedReads == 1 }
            await monitor.drainPendingRead()
            reader.post(text: "after")
            _ = monitor.tick()
            try await waitUntil { captured.last?.payload == .text("after") }
        }

        @MainActor
        @Test("Burst under .ask does not pile up concurrent reads and delivers the latest change")
        func burstUnderAskCoalescesWithoutStackingReads() async throws {
            let gate = AsyncGate()
            let reader = BlockingFakePasteboard(gate: gate)
            let monitor = MacPasteboardMonitor(
                reader: reader,
                activity: IdleActivitySource(),
                accessPolicy: MutableAccessPolicy(.ask),
                consentWaitThreshold: .milliseconds(20),
                frontmostApp: { "com.apple.TextEdit" })
            var captured: [PasteboardCapture] = []
            monitor.onCapture = { captured.append($0) }

            monitor.start()
            defer {
                gate.open()
                monitor.stop()
            }
            reader.post(text: "one")
            _ = monitor.tick()
            // Wait until the first read is actually stalled on the consent prompt,
            // then land a burst of newer copies before the user responds.
            try await waitUntil {
                reader.readAttempts == 1 && monitor.status == .waitingForSystemConsent
            }
            reader.post(text: "two")
            _ = monitor.tick()
            reader.post(text: "three")
            _ = monitor.tick()

            // Long enough for a second read to start if one had been scheduled.
            try await Task.sleep(for: .milliseconds(50))
            #expect(reader.readAttempts == 1, "must not spawn overlapping stalled .ask reads")
            #expect(monitor.status == .waitingForSystemConsent)

            gate.open()
            try await waitUntil {
                monitor.status == .running && captured.last?.payload == .text("three")
            }
            #expect(monitor.status == .running)
            #expect(captured.last?.payload == .text("three"))
        }

        @MainActor
        @Test("Allowing access during a prompt still captures the copy that was waiting")
        func allowDuringPromptKeepsQueuedCopy() async throws {
            let gate = AsyncGate()
            let reader = BlockingFakePasteboard(gate: gate)
            let policy = MutableAccessPolicy(.ask)
            var frontmost = "com.apple.TextEdit"
            let monitor = MacPasteboardMonitor(
                reader: reader,
                activity: IdleActivitySource(),
                accessPolicy: policy,
                consentWaitThreshold: .milliseconds(20),
                frontmostApp: { frontmost })
            var captured: [PasteboardCapture] = []
            monitor.onCapture = { captured.append($0) }

            monitor.start()
            defer {
                gate.open()
                monitor.stop()
            }
            reader.post(text: "one")
            _ = monitor.tick()
            try await waitUntil { monitor.status == .waitingForSystemConsent }
            frontmost = "com.apple.Notes"
            reader.post(text: "two")
            _ = monitor.tick()
            frontmost = "com.apple.systempreferences"
            policy.set(.allowed)
            monitor.recheckAccess()
            #expect(monitor.status == .running)

            gate.open()
            try await waitUntil { captured.last?.payload == .text("two") }
            #expect(captured.last?.sourceAppBundleID == "com.apple.Notes")
        }

        @MainActor
        @Test("A denial while running reads nothing and ends by itself when access returns")
        func denialWhileRunningRecovers() async throws {
            let gate = AsyncGate()
            gate.open()
            let reader = BlockingFakePasteboard(gate: gate)
            let policy = MutableAccessPolicy(.allowed)
            let monitor = MacPasteboardMonitor(
                reader: reader,
                activity: IdleActivitySource(),
                accessPolicy: policy,
                frontmostApp: { "com.apple.TextEdit" })
            var captured: [PasteboardCapture] = []
            monitor.onCapture = { captured.append($0) }
            monitor.start()
            defer { monitor.stop() }

            policy.set(.denied)
            reader.post(text: "denied")
            _ = monitor.tick()
            #expect(monitor.status == .deniedByPrivacySettings)
            _ = monitor.tick()
            #expect(monitor.status == .deniedByPrivacySettings)
            #expect(reader.readAttempts == 0)

            policy.set(.allowed)
            _ = monitor.tick()
            #expect(monitor.status == .running)
            reader.post(text: "after")
            _ = monitor.tick()
            try await waitUntil { captured.count == 1 }
            #expect(captured.first?.payload == .text("after"))
        }

        @MainActor
        private func monitor(
            reading reader: BlockingFakePasteboard, under policy: MutableAccessPolicy
        ) -> MacPasteboardMonitor {
            MacPasteboardMonitor(
                reader: reader, activity: IdleActivitySource(), accessPolicy: policy,
                consentWaitThreshold: .milliseconds(20), frontmostApp: { "com.apple.TextEdit" })
        }

        @MainActor
        @Test("The first prompt ever, which turns the setting to Ask, also shows the wait")
        func firstPromptPublishesConsentWait() async throws {
            let gate = AsyncGate()
            let reader = BlockingFakePasteboard(gate: gate)
            let policy = MutableAccessPolicy(.allowed)
            let monitor = monitor(reading: reader, under: policy)
            monitor.start()
            defer {
                gate.open()
                monitor.stop()
            }

            reader.post(text: "first")
            _ = monitor.tick()
            policy.set(.ask)
            try await waitUntil { monitor.status == .waitingForSystemConsent }
        }

        @MainActor
        @Test("A denial still shows after a pause ends")
        func denialOutlastsAPause() {
            let reader = BlockingFakePasteboard(gate: AsyncGate())
            let policy = MutableAccessPolicy(.allowed)
            let monitor = monitor(reading: reader, under: policy)
            monitor.start()
            defer { monitor.stop() }
            policy.set(.denied)
            reader.post(text: "denied")
            _ = monitor.tick()

            monitor.pausedForScreenShare = true
            _ = monitor.tick()
            #expect(monitor.status == .pausedByScreenShare)
            monitor.pausedForScreenShare = false
            _ = monitor.tick()
            #expect(monitor.status == .deniedByPrivacySettings)
        }

        @MainActor
        @Test("Checking the permission while denied does not end the automatic recovery")
        func recheckWhileDeniedKeepsPolling() async throws {
            let reader = BlockingFakePasteboard(gate: AsyncGate())
            let policy = MutableAccessPolicy(.allowed)
            let monitor = monitor(reading: reader, under: policy)
            monitor.start()
            defer { monitor.stop() }
            policy.set(.denied)
            reader.post(text: "denied")
            _ = monitor.tick()
            monitor.recheckAccess()
            #expect(monitor.status == .deniedByPrivacySettings)

            // Only the monitor's own loop can notice this.
            policy.set(.allowed)
            try await waitUntil(attempts: 2_000) { monitor.status == .running }
        }

        @MainActor
        @Test("Stopping and starting during a prompt does not add a second prompt")
        func restartDuringPromptKeepsOneRead() async throws {
            let gate = AsyncGate()
            let reader = BlockingFakePasteboard(gate: gate)
            let monitor = monitor(reading: reader, under: MutableAccessPolicy(.ask))
            var captured: [PasteboardCapture] = []
            monitor.onCapture = { captured.append($0) }
            monitor.start()
            defer {
                gate.open()
                monitor.stop()
            }
            reader.post(text: "first")
            _ = monitor.tick()
            try await waitUntil { reader.readAttempts == 1 }

            monitor.stop()
            monitor.start()
            reader.post(text: "second")
            _ = monitor.tick()
            // The wait shows again, and the new copy waits behind the old read.
            try await waitUntil { monitor.status == .waitingForSystemConsent }
            #expect(reader.readAttempts == 1)

            gate.open()
            try await waitUntil { !captured.isEmpty }
            #expect(captured.map(\.payload) == [.text("second")])
        }

        /// Polls by turn budget rather than wall-clock deadline: under heavy
        /// parallel coverage runs on CI, a single main-actor sleep can exceed
        /// a wall-clock timeout before the detached read even gets scheduled.
        @MainActor
        private func waitUntil(
            attempts: Int = 500,
            condition: @MainActor () -> Bool
        ) async throws {
            for _ in 0..<attempts {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            if !condition() {
                Issue.record("Timed out waiting for monitor state transition")
            }
        }
    }

    private final class AsyncGate: @unchecked Sendable {
        private let semaphore = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var opened = false

        func wait() {
            let alreadyOpen = lock.withLock { opened }
            if alreadyOpen { return }
            semaphore.wait()
        }

        func open() {
            let shouldSignal = lock.withLock { () -> Bool in
                guard !opened else { return false }
                opened = true
                return true
            }
            if shouldSignal {
                semaphore.signal()
            }
        }
    }

    private final class BlockingFakePasteboard: PasteboardReading, @unchecked Sendable {
        private let lock = NSLock()
        private let gate: AsyncGate
        private let returnNil: Bool
        private var changeCount = 0
        private var text: String?
        private var attempts = 0
        private var completions = 0

        init(gate: AsyncGate, returnNil: Bool = false) {
            self.gate = gate
            self.returnNil = returnNil
        }

        var readAttempts: Int {
            lock.withLock { attempts }
        }

        var completedReads: Int {
            lock.withLock { completions }
        }

        func post(text: String) {
            lock.withLock {
                self.text = text
                changeCount += 1
            }
        }

        func currentChangeCount() -> Int {
            lock.withLock { changeCount }
        }

        func currentTypes() -> Set<String> {
            lock.withLock { text == nil ? [] : [NSPasteboard.PasteboardType.string.rawValue] }
        }

        func readPayload() -> PasteboardCapture.Payload? {
            lock.withLock { attempts += 1 }
            gate.wait()
            defer { lock.withLock { completions += 1 } }
            if returnNil { return nil }
            return lock.withLock { text.map(PasteboardCapture.Payload.text) }
        }
    }

    private final class MutableAccessPolicy: PasteboardAccessPolicy, @unchecked Sendable {
        private let lock = NSLock()
        private var verdict: PasteboardAccessVerdict

        init(_ initial: PasteboardAccessVerdict) {
            self.verdict = initial
        }

        func set(_ newVerdict: PasteboardAccessVerdict) {
            lock.withLock { verdict = newVerdict }
        }

        func currentVerdict() -> PasteboardAccessVerdict {
            lock.withLock { verdict }
        }
    }

    private struct IdleActivitySource: UserActivitySource {
        func secondsSinceLastUserInput() -> TimeInterval { 0 }
        func isScreenLocked() -> Bool { false }
    }
#endif
