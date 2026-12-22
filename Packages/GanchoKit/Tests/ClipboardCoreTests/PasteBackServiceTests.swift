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

        func currentText() -> String? {
            lock.withLock { current }
        }

        func clear(ifUnchangedSince changeCount: Int) {
            lock.withLock { _clears.append(changeCount) }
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
        concealedLifetime: Duration = PasteBackService.defaultConcealedLifetime
    ) -> PasteBackService {
        PasteBackService(
            writer: writer, poster: poster,
            keyCodeForV: { keyCode },
            isAccessibilityTrusted: { trusted },
            concealedLifetime: concealedLifetime)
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
            #expect(writer.writes.count == 1, "content must still be on the pasteboard")
            #expect(poster.posted.isEmpty)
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
            let service = makeService(
                writer: writer, poster: SpyPoster(), trusted: true,
                concealedLifetime: .milliseconds(10))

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
            let poster = SpyPoster()
            let service = makeService(writer: writer, poster: poster, trusted: true)

            service.paste(.text("new content"), restorePrevious: true)
            writer.simulateExternalCopy()

            try? await Task.sleep(for: .milliseconds(400))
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
            // Gancho's own non-concealed paste-back stays readable for back-to-back restores.
            #expect(
                SystemPasteboardWriter.restorableText(
                    "self-pasted",
                    types: [
                        "public.utf8-plain-text",
                        SensitivePasteboardTypes.selfWrite,
                        SensitivePasteboardTypes.transient,
                        SensitivePasteboardTypes.autoGenerated
                    ]) == "self-pasted")
            // Gancho's own concealed paste-back is still strictly refused.
            #expect(
                SystemPasteboardWriter.restorableText(
                    "self-secret",
                    types: [
                        "public.utf8-plain-text",
                        SensitivePasteboardTypes.selfWrite,
                        SensitivePasteboardTypes.concealed,
                        SensitivePasteboardTypes.transient,
                        SensitivePasteboardTypes.autoGenerated
                    ]) == nil)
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

    /// Real-pasteboard marker check — opt-in only: it overwrites the user's
    /// clipboard, which does not belong in the default suite.
    @Suite(
        "SystemPasteboardWriter — marker discipline",
        .enabled(
            if: ProcessInfo.processInfo.environment["GANCHO_PASTEBOARD_INTEGRATION"] == "1"))
    @MainActor
    struct SystemPasteboardWriterTests {
        @Test("Every write carries the self-write marker (no re-capture loops)")
        func markerAlwaysPresent() {
            let writer = SystemPasteboardWriter()
            writer.write(.text("gancho paste-back probe"), asPlainText: false)

            let types = NSPasteboard.general.types ?? []
            #expect(types.contains(MacPasteboardMonitor.selfWriteMarker))
            #expect(NSPasteboard.general.string(forType: .string) == "gancho paste-back probe")
            let concealed = NSPasteboard.PasteboardType(SensitivePasteboardTypes.concealed)
            #expect(!types.contains(concealed))
        }

        @Test("A concealed write carries the concealed and transient markers")
        func concealedMarkers() {
            let writer = SystemPasteboardWriter()
            writer.write(.text("gancho concealed probe"), asPlainText: false, concealed: true)

            let types = Set((NSPasteboard.general.types ?? []).map(\.rawValue))
            #expect(types.contains(MacPasteboardMonitor.selfWriteMarker.rawValue))
            #expect(types.contains(SensitivePasteboardTypes.concealed))
            #expect(types.contains(SensitivePasteboardTypes.transient))
        }

        @Test("Clearing empties the board only while nothing new was copied")
        func clearIfUnchanged() {
            let writer = SystemPasteboardWriter()
            let stale = writer.write(.text("first"), asPlainText: false, concealed: true)
            writer.write(.text("second"), asPlainText: false)

            writer.clear(ifUnchangedSince: stale)
            #expect(NSPasteboard.general.string(forType: .string) == "second")

            let current = writer.write(.text("third"), asPlainText: false, concealed: true)
            writer.clear(ifUnchangedSince: current)
            #expect(NSPasteboard.general.string(forType: .string) == nil)
            let clearedTypes = Set((NSPasteboard.general.types ?? []).map(\.rawValue))
            #expect(clearedTypes.contains(MacPasteboardMonitor.selfWriteMarker.rawValue))
            #expect(clearedTypes.contains(SensitivePasteboardTypes.transient))
        }
    }
#endif
