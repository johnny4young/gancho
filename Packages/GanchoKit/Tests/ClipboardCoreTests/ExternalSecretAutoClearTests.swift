#if os(macOS)
    import Foundation
    import GanchoKit
    import Synchronization
    import Testing

    @testable import ClipboardCore

    private final class FakePasteboardWriter: PasteboardWriting {
        private let state: Mutex<(changeCount: Int, clears: [Int])>

        init(changeCount: Int) { state = Mutex((changeCount, [])) }

        var changeCount: Int { state.withLock(\.changeCount) }
        var clears: [Int] { state.withLock(\.clears) }

        func copyElsewhere() { state.withLock { $0.changeCount += 1 } }

        func write(
            _ content: ClipContent, asPlainText: Bool, policy: PasteboardWritePolicy
        ) -> Int {
            state.withLock {
                $0.changeCount += 1
                return $0.changeCount
            }
        }

        func currentText() -> String? { nil }

        func clear(ifUnchangedSince changeCount: Int) -> Bool {
            state.withLock {
                guard $0.changeCount == changeCount else { return false }
                $0.clears.append(changeCount)
                $0.changeCount += 1
                return true
            }
        }
    }

    @Suite("External secret pasteboard auto-clear")
    @MainActor
    struct ExternalSecretAutoClearTests {
        private func makeCopier(
            _ writer: FakePasteboardWriter,
            sleep: @escaping @MainActor (Duration) async -> Void = { _ in }
        ) -> SecretAwareCopier {
            SecretAwareCopier(
                writer: writer, sleep: sleep, conceals: { { _ in false } }, onSecret: { _ in })
        }

        @Test("An untouched secret is cleared after the concealed lifetime, once")
        func clearsWhenUnchanged() async {
            let writer = FakePasteboardWriter(changeCount: 42)
            var slept: [Duration] = []
            var cleared = 0
            let copier = makeCopier(writer) { slept.append($0) }

            copier.scheduleExternalSecretClear(of: UUID(), at: 42) { cleared += 1 }
            await copier.externalSecretClearTask?.value

            #expect(slept == [.seconds(60)])
            #expect(writer.clears == [42])
            #expect(cleared == 1)
        }

        @Test("A newer copy is neither cleared nor reported as cleared")
        func skipsWhenChangeCountAdvanced() async {
            let writer = FakePasteboardWriter(changeCount: 10)
            var cleared = 0
            let copier = makeCopier(writer) { _ in writer.copyElsewhere() }

            copier.scheduleExternalSecretClear(of: UUID(), at: 10) { cleared += 1 }
            await copier.externalSecretClearTask?.value

            #expect(writer.clears.isEmpty)
            #expect(cleared == 0)
        }

        @Test("Cancelling stops the clear, for any clip or only for its own")
        func cancelStopsPendingClear() async {
            let writer = FakePasteboardWriter(changeCount: 7)
            var cleared = 0
            let clip = UUID()
            let copier = makeCopier(writer)

            for cancelled in [nil, clip] {
                copier.scheduleExternalSecretClear(of: clip, at: 7) { cleared += 1 }
                let pending = copier.externalSecretClearTask
                copier.cancelExternalSecretClear(of: cancelled)
                await pending?.value
                #expect(writer.clears.isEmpty)
            }

            copier.scheduleExternalSecretClear(of: clip, at: 7) { cleared += 1 }
            let pending = copier.externalSecretClearTask
            copier.cancelExternalSecretClear(of: UUID())
            await pending?.value
            #expect(writer.clears == [7])
            #expect(cleared == 1)
        }

        @Test("A newer secret replaces the timer; a late save of an older one does not")
        func onlyTheLatestSecretIsTimed() async {
            let writer = FakePasteboardWriter(changeCount: 20)
            var cleared: [Int] = []
            let copier = makeCopier(writer)

            copier.scheduleExternalSecretClear(of: UUID(), at: 20) { cleared.append(20) }
            let first = copier.externalSecretClearTask
            writer.copyElsewhere()
            copier.scheduleExternalSecretClear(of: UUID(), at: 21) { cleared.append(21) }
            let second = copier.externalSecretClearTask
            #expect(first?.isCancelled == true)

            copier.scheduleExternalSecretClear(of: UUID(), at: 20) { cleared.append(20) }
            await first?.value
            await second?.value
            #expect(writer.clears == [21])
            #expect(cleared == [21])
        }

        @Test("Quitting clears a secret copied from Gancho, never one from another app")
        func quitLeavesExternalSecretUntouched() async {
            let writer = FakePasteboardWriter(changeCount: 99)
            let copier = makeCopier(writer)

            copier.scheduleExternalSecretClear(of: UUID(), at: 99) {}
            let pending = copier.externalSecretClearTask
            copier.clearSecretBeforeQuitting()
            #expect(writer.clears.isEmpty)
            copier.cancelExternalSecretClear()
            await pending?.value

            copier.copy(.text("synthetic"), asPlainText: true, concealed: true)
            copier.clearSecretBeforeQuitting()
            #expect(writer.clears == [100])
        }
    }
#endif
