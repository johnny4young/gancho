#if os(macOS)
    import AppKit
    import CoreGraphics
    import Foundation
    import Testing

    @testable import ClipboardCore
    @testable import GanchoKit

    /// Records writes; thread-safe because restore happens from a Task.
    private final class SpyWriter: PasteboardWriting, @unchecked Sendable {
        struct Write {
            let content: ClipContent
            let plain: Bool
            let policy: PasteboardWritePolicy
            var concealed: Bool { policy.concealed }
        }

        private let lock = NSLock()
        private var _writes: [Write] = []
        private var _clears: [Int] = []
        private var _changeCount = 0
        var current: String?

        var writes: [Write] {
            lock.withLock { _writes }
        }

        /// The change counts each `clear(ifUnchangedSince:)` was asked about.
        var clears: [Int] {
            lock.withLock { _clears }
        }

        /// Simulates another app copying onto the pasteboard between writes.
        func simulateExternalCopy() {
            lock.withLock { _changeCount += 1 }
        }

        /// Each write bumps and returns the simulated pasteboard change count.
        func write(
            _ content: ClipContent, asPlainText: Bool, policy: PasteboardWritePolicy
        ) -> Int {
            lock.withLock {
                _writes.append(Write(content: content, plain: asPlainText, policy: policy))
                _changeCount += 1
                return _changeCount
            }
        }

        func writeIfUnchanged(
            _ content: ClipContent, asPlainText: Bool, policy: PasteboardWritePolicy,
            since changeCount: Int
        ) -> Int? {
            lock.withLock {
                guard _changeCount == changeCount else { return nil }
                _writes.append(Write(content: content, plain: asPlainText, policy: policy))
                _changeCount += 1
                return _changeCount
            }
        }

        var changeCount: Int {
            lock.withLock { _changeCount }
        }

        func currentText() -> String? {
            lock.withLock { current }
        }

        @discardableResult
        func clear(ifUnchangedSince changeCount: Int) -> Bool {
            lock.withLock {
                _clears.append(changeCount)
                return _changeCount == changeCount
            }
        }
    }

    private final class SpyPoster: KeyEventPosting, @unchecked Sendable {
        private let lock = NSLock()
        private var _posted: [CGKeyCode] = []

        var posted: [CGKeyCode] {
            lock.withLock { _posted }
        }

        func postCommandKey(keyCode: CGKeyCode) {
            lock.withLock { _posted.append(keyCode) }
        }

        func postKey(keyCode: CGKeyCode) {
            lock.withLock { _posted.append(keyCode) }
        }
    }

    @MainActor
    private func makeService(
        writer: SpyWriter, poster: SpyPoster, trusted: Bool, keyCode: CGKeyCode = 9,
        concealedLifetime: Duration = PasteBackService.defaultConcealedLifetime,
        conceals: @escaping @Sendable (String) -> Bool = { _ in false },
        onSecret: @escaping @MainActor (Bool) -> Void = { _ in },
        sleep: @escaping @MainActor (Duration) async -> Void = { _ in await Task.yield() },
        clearSleep: @escaping @MainActor (Duration) async -> Void = {
            try? await Task.sleep(for: $0)
        }
    ) -> PasteBackService {
        PasteBackService(
            copier: SecretAwareCopier(
                writer: writer, concealedLifetime: concealedLifetime, sleep: clearSleep,
                conceals: { conceals }, onSecret: onSecret),
            poster: poster,
            keyCodeForV: { keyCode },
            isAccessibilityTrusted: { trusted },
            concealedLifetime: concealedLifetime,
            sleep: sleep)
    }

    @Suite("PasteBackService — synthetic ⌘V")
    @MainActor
    struct PasteBackServiceTests {

        @Test("Writes the clip and posts ⌘V with the layout-resolved keycode")
        func pastesWithLayoutKeycode() {
            let writer = SpyWriter()
            let poster = SpyPoster()
            // Dvorak-QWERTY⌘ resolves V to a non-QWERTY code — inject 47.
            let service = makeService(
                writer: writer, poster: poster, trusted: true, keyCode: 47)

            let outcome = service.paste(.text("hello"))

            #expect(outcome == .pasted)
            #expect(writer.writes.map(\.content) == [.text("hello")])
            #expect(poster.posted == [47])
        }

        @Test("Missing Accessibility degrades to copied-only, no event posted")
        func accessibilityFallback() {
            let writer = SpyWriter()
            let poster = SpyPoster()
            let service = makeService(writer: writer, poster: poster, trusted: false)

            let outcome = service.paste(.text("hello"))

            #expect(outcome == .copiedOnly)
            #expect(
                writer.writes.map(\.policy) == [.explicitCopy()],
                "a copy the user pastes by hand still reaches their other devices")
            #expect(poster.posted.isEmpty)
        }

        @Test("Unchecked text is checked by the paste, and by the copy instead of it")
        func uncheckedText() {
            let writer = SpyWriter()
            var notices: [Bool] = []
            for (trusted, outcome) in [(true, PasteBackOutcome.pasted), (false, .copiedSecret)] {
                let service = makeService(
                    writer: writer, poster: SpyPoster(), trusted: trusted,
                    conceals: { _ in true }, onSecret: { notices.append($0) })
                #expect(service.paste(.text("unflagged")) == outcome)
            }
            #expect(
                writer.writes.map(\.policy) == [
                    .pasteBack(concealed: true), .explicitCopy(concealed: true)
                ])
            #expect(notices == [true], "only the copy says so")
        }

        @Test(
            "Into iPhone Mirroring, clean text may use Universal Clipboard and a secret is not pasted",
            arguments: [
                (PasteboardWritePolicy.iPhoneMirroringBundleID, false, .explicitCopy()),
                (PasteboardWritePolicy.iPhoneMirroringBundleID, true, nil),
                ("com.apple.TextEdit", false, .pasteBack()),
                ("com.apple.TextEdit", true, .pasteBack(concealed: true)),
                (nil, false, .pasteBack())
            ] as [(String?, Bool, PasteboardWritePolicy?)])
        func policyFollowsTarget(
            target: String?, concealed: Bool, expected: PasteboardWritePolicy?
        ) async {
            let writer = SpyWriter()
            let poster = SpyPoster()
            let service = makeService(writer: writer, poster: poster, trusted: true)

            let outcome = await service.pasteIntoFrontApp(
                .text("hello"), asPlainText: false, concealed: concealed, parts: nil
            ) { target }

            #expect(outcome == (expected == nil ? .secretNotPasted : .pasted))
            #expect(writer.writes.map(\.policy) == [expected].compactMap(\.self))
            #expect(poster.posted.count == writer.writes.count)
            #expect(
                PasteboardWritePolicy.paste(into: target, concealed: true).localOnly,
                "a secret never reaches the iPhone's clipboard")
        }

        @Test("Plain-text path forwards the flag to the writer (⌥Enter)")
        func plainTextFlag() {
            let writer = SpyWriter()
            let poster = SpyPoster()
            let service = makeService(writer: writer, poster: poster, trusted: true)

            service.paste(.text("rich"), asPlainText: true)

            #expect(writer.writes.first?.plain == true)
        }

        @Test("Restore-previous re-writes the prior clipboard after the paste")
        func restorePrevious() async {
            let writer = SpyWriter()
            writer.current = "what was there before"
            let poster = SpyPoster()
            let service = makeService(writer: writer, poster: poster, trusted: true)

            service.paste(.text("new content"), restorePrevious: true)

            // The restoration write lands after ~300ms.
            for _ in 0..<200 where writer.writes.count < 2 {
                try? await Task.sleep(for: .milliseconds(10))
            }
            #expect(
                writer.writes.map(\.content) == [
                    .text("new content"), .text("what was there before")
                ])
            #expect(writer.writes.map(\.policy) == [.pasteBack(concealed: false), .restore])
        }

        @Test("File references go through as file content for writeObjects")
        func fileReferences() {
            let writer = SpyWriter()
            let poster = SpyPoster()
            let service = makeService(writer: writer, poster: poster, trusted: true)

            let outcome = service.paste(.fileReferences(["/tmp/a.txt", "/tmp/b.txt"]))

            #expect(outcome == .pasted)
            #expect(
                writer.writes.map(\.content) == [.fileReferences(["/tmp/a.txt", "/tmp/b.txt"])])
        }

        @Test("An ordinary paste is not concealed and is never cleared")
        func ordinaryPasteStays() async {
            let writer = SpyWriter()
            let service = makeService(
                writer: writer, poster: SpyPoster(), trusted: true,
                concealedLifetime: .milliseconds(10))

            service.paste(.text("hello"))
            try? await Task.sleep(for: .milliseconds(100))

            #expect(writer.writes.map(\.concealed) == [false])
            #expect(writer.writes.map(\.policy) == [.pasteBack(concealed: false)])
            #expect(writer.clears.isEmpty)
        }

        @Test(
            "A secret is written concealed and cleared after its lifetime",
            arguments: [true, false])
        func concealedPasteIsCleared(trusted: Bool) async {
            let writer = SpyWriter()
            let service = makeService(
                writer: writer, poster: SpyPoster(), trusted: trusted,
                concealedLifetime: .milliseconds(20))

            service.paste(.text("s3cr3t"), concealed: true)

            #expect(writer.writes.map(\.concealed) == [true])
            for _ in 0..<200 where writer.clears.isEmpty {
                try? await Task.sleep(for: .milliseconds(10))
            }
            // Cleared only if the board still holds the change the paste made.
            #expect(writer.clears == [1])
        }

        @Test("A secret is not cleared before its lifetime")
        func concealedPasteWaits() async {
            let writer = SpyWriter()
            let service = makeService(
                writer: writer, poster: SpyPoster(), trusted: true,
                concealedLifetime: .seconds(30))

            service.paste(.text("s3cr3t"), concealed: true)
            try? await Task.sleep(for: .milliseconds(100))

            #expect(writer.clears.isEmpty)
        }

        @Test("Restoring the previous clipboard replaces a secret instead of clearing")
        func concealedPasteWithRestore() async {
            let writer = SpyWriter()
            writer.current = "what was there before"
            // A scheduled clear fires at once, ahead of the restore queued after it.
            let service = makeService(
                writer: writer, poster: SpyPoster(), trusted: true, clearSleep: { _ in })

            service.paste(.text("s3cr3t"), restorePrevious: true, concealed: true)
            for _ in 0..<200 where writer.writes.count < 2 {
                try? await Task.sleep(for: .milliseconds(10))
            }

            #expect(
                writer.writes.map(\.content) == [.text("s3cr3t"), .text("what was there before")])
            #expect(writer.writes.map(\.policy) == [.pasteBack(concealed: true), .restore])
            #expect(writer.clears.isEmpty)
        }

        @Test("Without Accessibility a restore never happens, so the secret is still cleared")
        func concealedCopyOnlyWithRestore() async {
            let writer = SpyWriter()
            writer.current = "what was there before"
            let service = makeService(
                writer: writer, poster: SpyPoster(), trusted: false,
                concealedLifetime: .milliseconds(20))

            service.paste(.text("s3cr3t"), restorePrevious: true, concealed: true)
            for _ in 0..<200 where writer.clears.isEmpty {
                try? await Task.sleep(for: .milliseconds(10))
            }

            #expect(writer.writes.map(\.content) == [.text("s3cr3t")])
            #expect(writer.clears == [1])
        }

        @Test("Restore-previous skips restoring if another clipboard write landed during the delay")
        func restorePreviousDoesNotOverwriteConcurrentCopy() async {
            let writer = SpyWriter()
            writer.current = "what was there before"
            var slept: [Duration] = []
            let service = makeService(
                writer: writer, poster: SpyPoster(), trusted: true,
                sleep: {
                    slept.append($0)
                    writer.simulateExternalCopy()
                })

            service.paste(.text("new content"), restorePrevious: true)
            // The restore runs in the same main-actor turn as the injected sleep.
            for _ in 0..<1_000 where slept.isEmpty { await Task.yield() }

            #expect(slept == [PasteBackService.readingTime])
            #expect(writer.writes.map(\.content) == [.text("new content")])
        }

        @Test("Prior concealed or transient clipboard text is never snapshotted for restore")
        func vetoedPriorTextNotRestored() {
            for veto in SensitivePasteboardTypes.captureVeto {
                #expect(
                    SystemPasteboardWriter.restorableText(
                        "s3cr3t", types: ["public.utf8-plain-text", veto]) == nil)

                var readCalls = 0
                let result = SystemPasteboardWriter.readRestorableText(
                    changeCount: { 1 },
                    types: { ["public.utf8-plain-text", veto] },
                    readString: {
                        readCalls += 1
                        return "s3cr3t"
                    })
                #expect(result == nil)
                #expect(readCalls == 0, "vetoed pasteboard must never invoke readString (\(veto))")
            }

            // A concurrent swap during readString returns nil.
            var count = 1
            let swapped = SystemPasteboardWriter.readRestorableText(
                changeCount: { count },
                types: { ["public.utf8-plain-text"] },
                readString: {
                    count += 1
                    return "swapped"
                })
            #expect(swapped == nil)

            #expect(
                SystemPasteboardWriter.restorableText(
                    "ordinary", types: ["public.utf8-plain-text"]) == "ordinary")
        }

        @MainActor
        @Test("The caret moves back with plain left arrows, within the cap, when trusted")
        func caretMove() {
            let poster = SpyPoster()
            let service = makeService(writer: SpyWriter(), poster: poster, trusted: true)
            service.moveCaretBack(by: 3)
            #expect(poster.posted == [123, 123, 123])

            service.moveCaretBack(by: 0)
            service.moveCaretBack(by: -1)
            service.moveCaretBack(by: PasteBackService.maximumCaretMove + 1)
            #expect(poster.posted.count == 3)

            let untrusted = SpyPoster()
            makeService(writer: SpyWriter(), poster: untrusted, trusted: false).moveCaretBack(by: 3)
            #expect(untrusted.posted.isEmpty)
        }
    }
#endif
