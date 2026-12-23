#if os(macOS)
    import ClipboardCore
    import Foundation
    import GanchoAI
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
            answering outcome: PasteBackOutcome,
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
                    noticeSwitchedApps: { log.steps.append("switched") }))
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
            #expect(!PasteBackDelivery.cancelled.stampsPasteTime)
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

        @Test("Unflagged secrets and secret merged parts conceal Accessibility paste-back")
        func concealmentResolvesUnflaggedSecretsAndExceptions() async throws {
            let secret = "db pass" + "word: hunter2-is-bad"
            let plainItem = ClipItem(kind: .code, preview: "db", contentHash: "c")

            let secretDecision = try #require(
                await PasteConcealment.resolve(
                    item: plainItem, content: .text(secret), canPostPaste: true, policy: .default))
            #expect(
                secretDecision == PasteConcealmentDecision(concealed: true, waitedForScan: false))
            // Into iPhone Mirroring, concealed paste-back must stay local-only.
            #expect(
                PasteboardWritePolicy.paste(
                    into: "com.apple.ScreenContinuity", concealed: secretDecision.concealed
                ).localOnly)

            // Merged clip with a standalone JWT in part 2.
            let jwt =
                "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9."
                + "eyJzdWIiOiIxMjM0NTY3ODkwIn0."
                + "dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U"
            let mergedText = "heading\n" + jwt
            let mergedItem = ClipItem(
                kind: .text, preview: "heading", contentHash: "m",
                parts: ClipParts(separator: .newline, lengths: ["heading".count, jwt.count]))
            let mergedDecision = try #require(
                await PasteConcealment.resolve(
                    item: mergedItem, content: .text(mergedText), canPostPaste: true,
                    policy: .default))
            #expect(
                mergedDecision == PasteConcealmentDecision(concealed: true, waitedForScan: false))

            // User "Not a secret" exception overrides detection.
            var allowedPolicy = SecretDetectionPolicy(
                exceptionKey: SecretExceptionKey(bytes: Data(repeating: 0x42, count: 32)))
            allowedPolicy.allow(fullText: secret)
            let allowedDecision = try #require(
                await PasteConcealment.resolve(
                    item: plainItem, content: .text(secret), canPostPaste: true,
                    policy: allowedPolicy))
            #expect(
                allowedDecision == PasteConcealmentDecision(concealed: false, waitedForScan: false))
        }

        @Test("Copy-only mode bypasses slow scan; Accessibility scans >4 KiB off-main")
        func copyOnlyBypassAndLargeOffMainScan() async throws {
            let item = ClipItem(kind: .text, preview: "long", contentHash: "l")
            let longSecret =
                String(repeating: "a", count: 5_000) + "\ndb pass" + "word: hunter2-is-bad"
            let longPlain = String(repeating: "hello ", count: 1_000)

            let copyOnly = try #require(
                await PasteConcealment.resolve(
                    item: item, content: .text(longSecret), canPostPaste: false, policy: .default))
            #expect(copyOnly == PasteConcealmentDecision(concealed: false, waitedForScan: false))

            let scannedSecret = try #require(
                await PasteConcealment.resolve(
                    item: item, content: .text(longSecret), canPostPaste: true, policy: .default))
            #expect(scannedSecret == PasteConcealmentDecision(concealed: true, waitedForScan: true))

            let scannedPlain = try #require(
                await PasteConcealment.resolve(
                    item: item, content: .text(longPlain), canPostPaste: true, policy: .default))
            #expect(scannedPlain == PasteConcealmentDecision(concealed: false, waitedForScan: true))
        }

        @Test("PasteScanGate deduplicates same key, cancels only matching origin, and queues stack")
        func pasteScanGateIsolationAndOrdering() async {
            let gate = PasteScanGate()
            let firstID = UUID()
            let secondID = UUID()
            let (firstReady, finishFirst) = AsyncStream<Void>.makeStream()
            let (secondReady, finishSecond) = AsyncStream<Void>.makeStream()
            var delivered: [UUID] = []

            let firstTask = Task {
                await gate.run(
                    key: .init(itemID: firstID, asPlainText: false),
                    origin: .other,
                    scan: {
                        for await _ in firstReady {}
                        return Task.isCancelled
                            ? nil : PasteConcealmentDecision(concealed: false, waitedForScan: true)
                    },
                    deliver: { _ in
                        delivered.append(firstID)
                        return .delivered(.pasted)
                    })
            }
            await Task.yield()

            // Duplicate of firstID while scanning is dropped as .cancelled.
            let dup = await gate.run(
                key: .init(itemID: firstID, asPlainText: false),
                origin: .other,
                scan: { PasteConcealmentDecision(concealed: false, waitedForScan: false) },
                deliver: { _ in .delivered(.pasted) })
            #expect(dup == .cancelled)

            // Distinct item queues behind firstID (e.g. rapid Paste Stack).
            let secondTask = Task {
                await gate.run(
                    key: .init(itemID: secondID, asPlainText: false),
                    origin: .other,
                    scan: {
                        for await _ in secondReady {}
                        return PasteConcealmentDecision(concealed: false, waitedForScan: true)
                    },
                    deliver: { _ in
                        delivered.append(secondID)
                        return .delivered(.pasted)
                    })
            }
            // Panel hide must not cancel .other pastes.
            let panelID = UUID()
            let panelTask = Task {
                await gate.run(
                    key: .init(itemID: panelID, asPlainText: false),
                    origin: .panel,
                    scan: { PasteConcealmentDecision(concealed: false, waitedForScan: true) },
                    deliver: { _ in
                        delivered.append(panelID)
                        return .delivered(.pasted)
                    })
            }
            await Task.yield()
            gate.cancel(origin: .panel)
            #expect(await panelTask.value == .cancelled)

            finishFirst.finish()
            finishSecond.finish()
            #expect(await firstTask.value == .delivered(.pasted))
            #expect(await secondTask.value == .delivered(.pasted))
            #expect(delivered == [firstID, secondID])
        }
    }
#endif
