#if os(macOS)
    import ClipboardCore
    import GanchoKit
    import Testing

    @testable import GanchoAppCore

    /// The paste sequence every macOS entry point shares. Every effect is a
    /// recorder: what must hold on any machine is the order the effects run in,
    /// what the reuse ledger is told, and that a clip which could not be loaded
    /// changes nothing.
    @MainActor
    @Suite("Paste-back workflow")
    struct PasteBackWorkflowTests {
        /// Every effect the workflow triggered, in order.
        private final class Log {
            var steps: [String] = []
            var pastedPlainText: Bool?
            var recordedTargets: [String?] = []
        }

        private let target = "com.example.editor"

        private func deliver(
            _ content: ClipContent?,
            answering outcome: PasteBackOutcome?,
            asPlainText: Bool = false,
            intendedTarget target: String? = "com.example.editor",
            inFront front: String? = "com.example.editor",
            onlyIntoIntended: Bool = false,
            into log: Log
        ) async -> PasteBackDelivery {
            let workflow = PasteBackWorkflow(
                effects: .init(
                    hidePanel: { log.steps.append("hide") },
                    waitForFocusToReturn: { log.steps.append("wait") },
                    currentTarget: { log.steps.contains("wait") ? front : nil },
                    paste: { _, plain in
                        log.steps.append("paste")
                        log.pastedPlainText = plain
                        return outcome
                    },
                    noticeCopyOnly: { log.steps.append("notice") },
                    noticeSwitchedApps: { log.steps.append("switched") },
                    noticeSecretNotPasted: { log.steps.append("secret") }))
            return await workflow.deliver(
                content,
                asPlainText: asPlainText,
                intendedTarget: target,
                onlyIntoIntended: onlyIntoIntended,
                endInterval: { log.steps.append("end") },
                recordReuse: { confirmed in
                    log.steps.append("record")
                    log.recordedTargets.append(confirmed)
                })
        }

        @Test("A paste action stamps the paste time even when it was only copied")
        func pasteTimeFollowsDelivery() {
            #expect(PasteBackDelivery.delivered(.pasted).stampsPasteTime)
            #expect(PasteBackDelivery.delivered(.copiedOnly).stampsPasteTime)
            #expect(!PasteBackDelivery.unavailable.stampsPasteTime)
            #expect(!PasteBackDelivery.secretNotPasted.stampsPasteTime)
        }

        @Test("A paste given up because the app in front changed records no use")
        func givenUpDuringPaste() async {
            let log = Log()
            #expect(await deliver(.text("hello"), answering: nil, into: log) == .switchedApps)
            #expect(log.steps == ["hide", "wait", "paste", "end", "switched"])
        }

        @Test("A secret kept out of iPhone Mirroring is noticed and records no use")
        func secretNotPasted() async {
            let log = Log()
            let delivery = await deliver(
                .text("hello"), answering: .secretNotPasted, into: log)

            #expect(delivery == .secretNotPasted)
            #expect(log.steps == ["hide", "wait", "paste", "end", "secret"])
        }

        @Test("A clip that could not be loaded changes nothing but closes the interval")
        func unavailableContentChangesNothing() async {
            let log = Log()
            let delivery = await deliver(nil, answering: .pasted, into: log)

            #expect(delivery == .unavailable)
            // No hidden panel, no paste, no reuse: the user stays where they were.
            #expect(log.steps == ["end"])
        }

        @Test("The panel hides and focus returns before the paste is posted")
        func panelHidesAndFocusReturnsBeforeThePaste() async {
            let log = Log()
            _ = await deliver(.text("hello"), answering: .pasted, into: log)

            #expect(log.steps == ["hide", "wait", "paste", "end", "record"])
        }

        struct Switch {
            var intended: String? = "com.example.editor"
            var front: String? = "com.example.editor"
            var onlyIntoIntended = true
            var isRefused = false
        }

        @Test(
            "Text that took a while is not pasted into another app",
            arguments: [
                Switch(front: "com.example.chat", isRefused: true),
                Switch(front: nil, isRefused: true),
                Switch(),
                // Gancho itself was in front, so the app behind it was unknown.
                Switch(intended: nil),
                Switch(front: "com.example.chat", onlyIntoIntended: false)
            ])
        func switchedApps(_ apps: Switch) async {
            let log = Log()
            let delivery = await deliver(
                .text("hello"), answering: .pasted, intendedTarget: apps.intended,
                inFront: apps.front, onlyIntoIntended: apps.onlyIntoIntended, into: log)

            #expect(delivery == (apps.isRefused ? .switchedApps : .delivered(.pasted)))
            #expect(
                log.steps
                    == (apps.isRefused
                        ? ["hide", "wait", "end", "switched"]
                        : ["hide", "wait", "paste", "end", "record"]))
        }

        @Test("A posted paste credits the app it was meant for")
        func postedPasteCreditsTheIntendedApp() async {
            let log = Log()
            let delivery = await deliver(.text("hello"), answering: .pasted, into: log)

            #expect(delivery == .delivered(.pasted))
            #expect(log.recordedTargets == [target])
            #expect(!log.steps.contains("notice"), "nothing to warn about after a real paste")
        }

        @Test("A copy-only paste tells the user once and credits no app")
        func copyOnlyNoticesOnceAndCreditsNoApp() async {
            let log = Log()
            let delivery = await deliver(.text("hello"), answering: .copiedOnly, into: log)

            #expect(delivery == .delivered(.copiedOnly))
            // The whole sequence, not a count: the notice comes once, after the
            // interval closes and before the bookkeeping.
            #expect(log.steps == ["hide", "wait", "paste", "end", "notice", "record"])
            // Nothing reached the intended app, so it must not be credited.
            #expect(log.recordedTargets == [nil])
        }

        @Test("A copied secret was already announced, so there is no second notice")
        func copiedSecretIsNotNoticedAgain() async {
            let log = Log()
            _ = await deliver(.text("hello"), answering: .copiedSecret, into: log)

            #expect(log.steps == ["hide", "wait", "paste", "end", "record"])
            #expect(log.recordedTargets == [nil])
        }

        @Test(
            "The timing interval closes once, before the reuse bookkeeping",
            arguments: [PasteBackOutcome.pasted, .copiedOnly, .copiedSecret])
        func intervalClosesOnceBeforeBookkeeping(outcome: PasteBackOutcome) async throws {
            let log = Log()
            _ = await deliver(.text("hello"), answering: outcome, into: log)

            let end = try #require(log.steps.firstIndex(of: "end"))
            let record = try #require(log.steps.firstIndex(of: "record"))
            #expect(end < record)
            #expect(log.steps.filter { $0 == "end" }.count == 1)
        }

        @Test("Plain text reaches the paste exactly as asked", arguments: [true, false])
        func plainTextPassesThrough(asPlainText: Bool) async {
            let log = Log()
            _ = await deliver(
                .text("hello"), answering: .pasted, asPlainText: asPlainText, into: log)

            #expect(log.pastedPlainText == asPlainText)
        }
    }
#endif
