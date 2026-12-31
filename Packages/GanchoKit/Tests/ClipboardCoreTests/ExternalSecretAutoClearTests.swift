#if os(macOS)
    import Foundation
    import GanchoKit
    import Testing

    @testable import ClipboardCore

    private final class MockPasteboardWriter: PasteboardWriting, @unchecked Sendable {
        private let lock = NSLock()
        private var _changeCount = 0
        private var _clearedChangeCounts: [Int] = []

        var changeCount: Int {
            get { lock.withLock { _changeCount } }
            set { lock.withLock { _changeCount = newValue } }
        }

        var clearedChangeCounts: [Int] {
            lock.withLock { _clearedChangeCounts }
        }

        @discardableResult
        func write(
            _ content: ClipContent, asPlainText: Bool, policy: PasteboardWritePolicy
        ) -> Int {
            lock.withLock {
                _changeCount += 1
                return _changeCount
            }
        }

        func currentText() -> String? { nil }

        func clear(ifUnchangedSince changeCount: Int) {
            lock.withLock {
                guard _changeCount == changeCount else { return }
                _clearedChangeCounts.append(changeCount)
                _changeCount += 1
            }
        }
    }

    @Suite("External secret pasteboard auto-clear")
    @MainActor
    struct ExternalSecretAutoClearTests {
        @Test("Clears the pasteboard after lifetime when changeCount is unchanged and notifies")
        func clearsWhenUnchanged() async {
            let writer = MockPasteboardWriter()
            writer.changeCount = 42
            var clearedNotified = 0
            let copier = SecretAwareCopier(
                writer: writer,
                sleep: { _ in await Task.yield() },
                conceals: { { _ in false } },
                onSecret: { _ in })

            copier.scheduleExternalSecretClear(at: 42, after: .seconds(60)) {
                clearedNotified += 1
            }

            await copier.externalSecretClearTask?.value
            #expect(writer.clearedChangeCounts == [42])
            #expect(clearedNotified == 1)
        }

        @Test("Never clears or notifies if the user copied something newer before expiry")
        func skipsWhenChangeCountAdvanced() async {
            let writer = MockPasteboardWriter()
            writer.changeCount = 10
            var clearedNotified = 0
            let copier = SecretAwareCopier(
                writer: writer,
                sleep: { _ in
                    writer.changeCount = 11
                },
                conceals: { { _ in false } },
                onSecret: { _ in })

            copier.scheduleExternalSecretClear(at: 10, after: .seconds(60)) {
                clearedNotified += 1
            }

            await copier.externalSecretClearTask?.value
            #expect(writer.clearedChangeCounts.isEmpty)
            #expect(clearedNotified == 0)
        }

        @Test("Disabling the toggle cancels a pending external clear in flight")
        func cancelStopsPendingClear() async {
            let writer = MockPasteboardWriter()
            writer.changeCount = 7
            var clearedNotified = 0
            let copier = SecretAwareCopier(
                writer: writer,
                sleep: { _ in try? await Task.sleep(for: .seconds(30)) },
                conceals: { { _ in false } },
                onSecret: { _ in })

            copier.scheduleExternalSecretClear(at: 7, after: .seconds(60)) {
                clearedNotified += 1
            }
            let pending = copier.externalSecretClearTask
            copier.cancelExternalSecretClear()
            await pending?.value
            #expect(writer.clearedChangeCounts.isEmpty)
            #expect(clearedNotified == 0)
        }

        @Test("Consecutive external secrets cancel the previous timer and only clear the latest")
        func consecutiveSecretsCancelPreviousTask() async {
            let writer = MockPasteboardWriter()
            writer.changeCount = 20
            var clearedNotified = 0
            let copier = SecretAwareCopier(
                writer: writer,
                sleep: { duration in
                    if duration == .seconds(30) {
                        try? await Task.sleep(for: .seconds(30))
                    } else {
                        await Task.yield()
                    }
                },
                conceals: { { _ in false } },
                onSecret: { _ in })

            copier.scheduleExternalSecretClear(at: 20, after: .seconds(30)) {
                clearedNotified += 1
            }
            let first = copier.externalSecretClearTask
            writer.changeCount = 21
            copier.scheduleExternalSecretClear(at: 21, after: .seconds(60)) {
                clearedNotified += 1
            }

            await first?.value
            await copier.externalSecretClearTask?.value
            #expect(writer.clearedChangeCounts == [21])
            #expect(clearedNotified == 1)
        }

        @Test("Quitting Gancho clears Gancho-copied secrets but never wipes an external secret")
        func quitCleanupLeavesExternalSecretUntouched() async {
            let writer = MockPasteboardWriter()
            writer.changeCount = 99
            let copier = SecretAwareCopier(
                writer: writer,
                sleep: { _ in try? await Task.sleep(for: .seconds(30)) },
                conceals: { { _ in false } },
                onSecret: { _ in })

            copier.scheduleExternalSecretClear(at: 99, after: .seconds(60))
            copier.clearSecretBeforeQuitting()

            #expect(writer.clearedChangeCounts.isEmpty)
            copier.cancelExternalSecretClear()

            // Contrast: a Gancho-copied secret IS cleared on quit.
            _ = copier.copy(.text("gancho-secret"), asPlainText: true, concealed: true)
            let ganchoChange = writer.changeCount
            copier.clearSecretBeforeQuitting()
            #expect(writer.clearedChangeCounts == [ganchoChange])
        }

        @Test("Pre-read concealed pasteboard markers stay vetoed before capture or auto-clear")
        func concealedPasteboardTypesRemainVetoed() {
            let concealed: Set<String> = [
                SensitivePasteboardTypes.concealed, "public.utf8-plain-text"
            ]
            #expect(!SensitivePasteboardTypes.allowsInternalRead(types: concealed))
        }
    }
#endif
