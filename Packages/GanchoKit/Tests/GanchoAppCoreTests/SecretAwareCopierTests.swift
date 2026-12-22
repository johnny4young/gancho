#if os(macOS)
    import AppKit
    import GRDB
    import GanchoAI
    @_spi(GanchoInternal) import GanchoKit
    import Synchronization
    import Testing

    @testable import ClipboardCore
    @testable import GanchoAppCore

    /// Synthetic text the real detector flags, split so scanners skip this file.
    enum FakeSecret {
        /// Recognized only when it is the whole text.
        static let jwt =
            "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9" + ".eyJzdWIiOiIxMjM0NTY3ODkwIn0"
            + ".c2lnbmF0dXJl"
        /// Recognized only when it is the whole text.
        static let password = "Xk7#mQ9$" + "vL2@pR4w"
        static let line = "pass" + "word: hunter2-is-bad"
        static let long = longText + line
        static let longText = String(
            repeating: "An ordinary line of notes.\n",
            count: SecretAwareCopier.immediateCheckLimit / 20)
    }

    /// Stands in for the pasteboard, so no test reaches the user's clipboard.
    final class FakePasteboard: PasteboardWriting {
        struct Write: Equatable {
            let content: ClipContent
            let policy: PasteboardWritePolicy
        }
        private struct State {
            var changeCount = 0
            var writes: [Write] = []
        }

        private let state = Mutex(State())
        let clears: AsyncStream<Int>
        private let cleared: AsyncStream<Int>.Continuation

        init() { (clears, cleared) = AsyncStream.makeStream() }

        var writes: [Write] { state.withLock(\.writes) }
        var policies: [PasteboardWritePolicy] { writes.map(\.policy) }
        var changeCount: Int { state.withLock(\.changeCount) }

        func copyElsewhere() { state.withLock { $0.changeCount += 1 } }

        func write(
            _ content: ClipContent, asPlainText: Bool, policy: PasteboardWritePolicy
        ) -> Int {
            state.withLock {
                $0.changeCount += 1
                $0.writes.append(Write(content: content, policy: policy))
                return $0.changeCount
            }
        }

        func writeIfUnchanged(
            _ content: ClipContent, asPlainText: Bool, policy: PasteboardWritePolicy,
            since changeCount: Int
        ) -> Int? {
            guard self.changeCount == changeCount else { return nil }
            return write(content, asPlainText: asPlainText, policy: policy)
        }

        func currentText() -> String? { nil }
        func clear(ifUnchangedSince changeCount: Int) { cleared.yield(changeCount) }
    }

    @MainActor final class SecretNotices {
        /// One entry per notice: whether the copy stood in for a paste.
        var insteadOfPaste: [Bool] = []
    }

    @Suite("Copies that read as a secret") @MainActor
    struct SecretAwareCopierTests {
        private let board = FakePasteboard()
        private let notices = SecretNotices()

        private func makeCopier(
            policy: @escaping @MainActor () -> SecretDetectionPolicy = { .default }
        ) -> SecretAwareCopier {
            SecretAwareCopier(
                writer: board, policy: policy,
                onSecret: { [notices] in notices.insteadOfPaste.append($0) })
        }

        @Test("Short text is checked first and written once", arguments: [true, false])
        func shortText(isSecret: Bool) {
            let text = isSecret ? FakeSecret.jwt : "lunch at noon"
            let notice = makeCopier().copy(.text(text), asPlainText: true)

            #expect(notice == (isSecret ? .secret : .copied))
            #expect(board.policies == [.explicitCopy(concealed: isSecret)])
            #expect(notices.insteadOfPaste == (isSecret ? [false] : []))
        }

        @Test(
            "A part that is a secret conceals text that hides it",
            arguments: [FakeSecret.jwt, FakeSecret.password])
        func secretPart(secret: String) {
            let joined = "Deploy notes\n\n" + secret
            #expect(!SensitiveDataDetector().shouldConceal(joined), "only the part shows it")

            makeCopier().copy(
                .text(joined), parts: ["Deploy notes", secret], asPlainText: true)
            #expect(board.policies == [.explicitCopy(concealed: true)])
        }

        @Test("A secret that only the joined text shows is concealed")
        func secretAcrossParts() {
            let parts = ["password:", "hunter2-is-bad"]
            let detector = SensitiveDataDetector()
            #expect(!parts.contains { detector.shouldConceal($0) })

            makeCopier().copy(
                .text(parts.joined(separator: " ")), parts: parts, asPlainText: true)
            #expect(board.policies == [.explicitCopy(concealed: true)])
        }

        @Test("Rich text is checked through its words; an image has none")
        func binaryContent() throws {
            let words = NSAttributedString(string: FakeSecret.jwt)
            let rtf = try words.data(
                from: NSRange(location: 0, length: words.length),
                documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
            let copier = makeCopier()
            copier.copy(
                .binary(data: rtf, typeIdentifier: RichText.typeIdentifier), asPlainText: false)
            copier.copy(
                .binary(data: Data(count: 100_000), typeIdentifier: "public.png"),
                asPlainText: false)

            #expect(
                board.policies == [.explicitCopy(concealed: true), .explicitCopy()])
            #expect(copier.check == nil)
        }

        private final class Settings {
            var policy = SecretDetectionPolicy(exceptionKey: .random())
        }

        @Test("\"Not a secret\" is honored, as saved when the copy starts")
        func exceptions() {
            let settings = Settings()
            let copier = makeCopier(policy: { settings.policy })
            copier.copy(.text(FakeSecret.line), asPlainText: true)
            settings.policy.allow(
                fullText: FakeSecret.line,
                matchedFragments: SensitiveDataDetector().allFindings(FakeSecret.line)
                    .map(\.matchedFragment))
            copier.copy(.text(FakeSecret.line), asPlainText: true)

            #expect(board.policies == [.explicitCopy(concealed: true), .explicitCopy()])
        }

        @Test("Long clean text is concealed at once, then becomes an ordinary copy")
        func longCleanText() async {
            let copier = makeCopier()
            let content = ClipContent.text(FakeSecret.longText)
            #expect(copier.copy(content, asPlainText: true) == .copied)
            #expect(board.policies == [.explicitCopy(concealed: true)], "written, not yet checked")

            await copier.check?.value
            #expect(
                board.writes == [
                    .init(content: content, policy: .explicitCopy(concealed: true)),
                    .init(content: content, policy: .explicitCopy())
                ])
            #expect(notices.insteadOfPaste.isEmpty)
        }

        @Test("A secret in long text stays concealed, and the user is told once")
        func longSecret() async {
            let copier = makeCopier()
            copier.copy(.text(FakeSecret.long), asPlainText: true, insteadOfPaste: true)
            #expect(notices.insteadOfPaste.isEmpty)

            await copier.check?.value
            #expect(board.policies == [.explicitCopy(concealed: true)])
            #expect(notices.insteadOfPaste == [true])
        }

        @Test("Long text is written before it is checked, and checked off the main thread")
        func longTextLeavesTheMainThreadFree() async {
            let seen = Mutex<[(onMain: Bool, writes: Int)]>([])
            let copier = SecretAwareCopier(
                writer: board,
                conceals: { [board] in
                    { _ in
                        seen.withLock { $0.append((pthread_main_np() != 0, board.writes.count)) }
                        return false
                    }
                }, onSecret: { _ in })
            copier.copy(.text(FakeSecret.longText), asPlainText: true)
            await copier.check?.value

            let checks = seen.withLock { $0 }
            #expect(checks.map(\.onMain) == [false])
            #expect(checks.map(\.writes) == [1])
        }

        @Test("Something copied during the check is left alone", arguments: [true, false])
        func clipboardChangedDuringCheck(isSecret: Bool) async {
            let copier = makeCopier()
            copier.copy(
                .text(isSecret ? FakeSecret.long : FakeSecret.longText), asPlainText: true)
            board.copyElsewhere()

            await copier.check?.value
            #expect(board.writes.count == 1)
            #expect(notices.insteadOfPaste.isEmpty, "the secret is already gone")
        }

        @Test("A later copy wins over one still being checked")
        func laterCopyWins() async {
            let copier = makeCopier()
            copier.copy(.text(FakeSecret.longText), asPlainText: true)
            let earlier = copier.check
            copier.copy(.text("later"), asPlainText: true)

            await earlier?.value
            #expect(board.writes.last == .init(content: .text("later"), policy: .explicitCopy()))
            #expect(board.writes.count == 2)
        }

        @Test("A copy being read survives the end of an earlier check, not a later copy")
        func tickets() async {
            let copier = makeCopier()
            copier.copy(.text(FakeSecret.longText), asPlainText: true)
            let ticket = copier.begin()
            let revision = copier.revision
            await copier.check?.value
            #expect(board.writes.count == 2)
            #expect(copier.isCurrent(ticket))
            #expect(copier.revision == revision)

            let later = copier.begin()
            #expect(!copier.isCurrent(ticket))
            board.copyElsewhere()
            #expect(!copier.isCurrent(later))
        }

        /// The notice says a minute.
        @Test(
            "Every secret is cleared after a minute", .timeLimit(.minutes(1)),
            arguments: [FakeSecret.jwt, FakeSecret.long])
        func secretIsCleared(secret: String) async {
            #expect(PasteBackService.defaultConcealedLifetime == .seconds(60))
            let copier = SecretAwareCopier(
                writer: board, concealedLifetime: .zero,
                conceals: { { SensitiveDataDetector().shouldConceal($0) } }, onSecret: { _ in })
            copier.copy(.text(secret), asPlainText: true)

            var clears = board.clears.makeAsyncIterator()
            #expect(await clears.next() == 1)
        }

        @Test("On a real pasteboard, only checked text loses the marker and the host-only scope")
        func realPasteboard() async {
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            let scopes = Mutex<[NSPasteboard.ContentsOptions]>([])
            let copier = SecretAwareCopier(
                writer: SystemPasteboardWriter(
                    pasteboardName: pasteboard.name,
                    prepare: { board, options in
                        scopes.withLock { $0.append(options) }
                        board.prepareForNewContents(with: options)
                    }),
                policy: { .default }, onSecret: { _ in })
            let concealed = NSPasteboard.PasteboardType(SensitivePasteboardTypes.concealed)

            copier.copy(.text(FakeSecret.longText), asPlainText: true)
            #expect(pasteboard.string(forType: .string) == FakeSecret.longText)
            #expect(pasteboard.types?.contains(concealed) == true)

            await copier.check?.value
            #expect(pasteboard.string(forType: .string) == FakeSecret.longText)
            #expect(pasteboard.types?.contains(concealed) == false)
            #expect(scopes.withLock { $0 } == [.currentHostOnly, []])
        }
    }

    /// Each entry point that copies, with a secret its clip was never flagged for.
    @Suite("Copy routes conceal an unflagged secret") @MainActor
    struct SecretCopyRouteTests {
        private let board = FakePasteboard()
        private let store: GRDBClipboardStore
        private let copier: SecretAwareCopier

        init() throws {
            store = GRDBClipboardStore(
                writer: try DatabaseQueue(),
                blobs: BlobStore(
                    directory: FileManager.default.temporaryDirectory.appendingPathComponent(
                        "copy-routes-\(UUID())")))
            try store.migrate()
            copier = SecretAwareCopier(writer: board, policy: { .default }, onSecret: { _ in })
        }

        private func save(_ text: String, parts: ClipParts? = nil) async throws -> ClipItem {
            var item = ClipItem(preview: "Deploy token", contentHash: text)
            item.parts = parts
            try await store.insert(item, content: .text(text))
            return item
        }

        private func copyClip(
            _ item: ClipItem, isAllowed: () -> Bool = { true },
            whileReading: @escaping @Sendable () async -> Void = {}
        ) async -> SecretAwareCopier.Notice? {
            await copier.copyClip(
                id: item.id, metadata: { [store] in try await store.item(id: $0) },
                content: { [store] in
                    await whileReading()
                    return try await store.content(for: $0)
                }, isAllowed: isAllowed)
        }

        @Test("Copying a clip")
        func clip() async throws {
            #expect(await copyClip(try save(FakeSecret.jwt)) == .secret)
            #expect(await copyClip(try save("lunch at noon")) == .copied)
            #expect(board.policies == [.explicitCopy(concealed: true), .explicitCopy()])
        }

        @Test("Copying or pasting a merged clip, one part of which is a secret")
        func mergedClip() async throws {
            let (text, parts) = try #require(
                ClipParts.join(["Deploy notes", FakeSecret.jwt], separator: .newline))
            #expect(await copyClip(try save(text, parts: parts)) == .secret)
            let service = PasteBackService(
                copier: copier, poster: SilentPoster(), keyCodeForV: { 9 },
                isAccessibilityTrusted: { false })
            #expect(service.paste(.text(text), parts: parts) == .copiedSecret)
        }

        @Test("A clip is not copied once paused, or over something newer")
        func refusedClip() async throws {
            let item = try await save("lunch at noon")
            #expect(await copyClip(item, isAllowed: { false }) == nil)
            let copied = await copyClip(item, whileReading: { [board] in board.copyElsewhere() })
            #expect(copied == nil)
            #expect(board.writes.isEmpty)
        }

        @Test("Copying combined text")
        func combinedText() async throws {
            let ids = [try await save("Deploy notes").id, try await save(FakeSecret.jwt).id]
            let parts = try await CombinedTextService().load(ids: ids, from: store)
            let outcome = try await CombinedTextCopy.perform(
                expected: parts, separator: "\n\n", from: store, copier: copier,
                isAllowed: { true })

            #expect(outcome == .copied)
            #expect(
                board.writes == [
                    .init(
                        content: .text("Deploy notes\n\n" + FakeSecret.jwt),
                        policy: .explicitCopy(concealed: true))
                ])
        }

        @Test("Copying selected context")
        func selectedContext() async throws {
            let ids = [try await save("Deploy notes").id, try await save(FakeSecret.jwt).id]
            let parts = try await CombinedTextService().load(ids: ids, from: store)
            let outcome = try await SelectedContextDelivery.copy(
                expected: parts, from: store, copier: copier, isAllowed: { true })

            #expect(outcome == .delivered)
            #expect(board.policies == [.explicitCopy(concealed: true)])
        }

        @Test("Approved text from an image is checked like any other part")
        func recognizedText() throws {
            let image = CombinedTextPart(id: UUID(), content: .recognizedText(FakeSecret.jwt))
            let note = CombinedTextPart(id: UUID(), content: .text("Deploy notes"))
            let prepared = try SelectedContextFormatter.format(
                [note, image], approvedRecognizedText: [image.id])
            #expect(prepared.texts == ["Deploy notes", FakeSecret.jwt])
        }

        @Test("Pasting without Accessibility, which is a copy")
        func pasteWithoutAccessibility() {
            let service = PasteBackService(
                copier: copier, poster: SilentPoster(), keyCodeForV: { 9 },
                isAccessibilityTrusted: { false })
            #expect(service.paste(.text(FakeSecret.jwt)) == .copiedSecret)
            #expect(board.policies == [.explicitCopy(concealed: true)])
        }

        private struct SilentPoster: KeyEventPosting {
            func postCommandKey(keyCode: CGKeyCode) {}
            func postKey(keyCode: CGKeyCode) {}
        }
    }
#endif
