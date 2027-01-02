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
        static let password = "Synthetic-4Q2vT9!"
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
        struct Clear: Equatable {
            let change: Int
            let onMain: Bool
        }
        let clears: AsyncStream<Clear>
        private let cleared: AsyncStream<Clear>.Continuation

        init() { (clears, cleared) = AsyncStream.makeStream() }

        var writes: [Write] { state.withLock(\.writes) }
        var policies: [PasteboardWritePolicy] { writes.map(\.policy) }
        var changeCount: Int { state.withLock(\.changeCount) }

        func finish() { cleared.finish() }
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
        @discardableResult
        func clear(ifUnchangedSince changeCount: Int) -> Bool {
            guard self.changeCount == changeCount else { return false }
            cleared.yield(Clear(change: changeCount, onMain: pthread_main_np() != 0))
            return true
        }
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
            "Every secret is cleared after a minute, on the main thread, where copies run",
            .timeLimit(.minutes(1)),
            arguments: [FakeSecret.jwt, FakeSecret.long])
        func secretIsCleared(secret: String) async {
            #expect(PasteBackService.defaultConcealedLifetime == .seconds(60))
            let copier = SecretAwareCopier(
                writer: board, concealedLifetime: .zero,
                conceals: { { SensitiveDataDetector().shouldConceal($0) } }, onSecret: { _ in })
            copier.copy(.text(secret), asPlainText: true)

            var clears = board.clears.makeAsyncIterator()
            #expect(await clears.next() == .init(change: 1, onMain: true))
        }

        @Test("Quitting clears a secret at once, never a newer or an unchecked copy")
        func quitting() async {
            func clears(after act: (SecretAwareCopier, FakePasteboard) async -> Void) async -> Int {
                let board = FakePasteboard()
                let copier = SecretAwareCopier(
                    writer: board, policy: { .default }, onSecret: { _ in })
                await act(copier, board)
                copier.clearSecretBeforeQuitting()
                board.finish()
                var count = 0
                for await _ in board.clears { count += 1 }
                return count
            }
            let short = await clears { copier, _ in
                copier.copy(.text(FakeSecret.jwt), asPlainText: true)
            }
            let long = await clears { copier, _ in
                copier.copy(.text(FakeSecret.long), asPlainText: true)
                await copier.check?.value
            }
            let pasted = await clears { copier, _ in
                let service = PasteBackService(
                    copier: copier, poster: SilentPoster(), keyCodeForV: { 9 },
                    isAccessibilityTrusted: { true })
                service.paste(.text(FakeSecret.jwt), concealed: true)
            }
            let secrets: [Int] = [short, long, pasted]
            #expect(secrets == [1, 1, 1])

            let newer = await clears { copier, board in
                copier.copy(.text(FakeSecret.jwt), asPlainText: true)
                board.copyElsewhere()
            }
            let clean = await clears { copier, _ in
                copier.copy(.text("lunch at noon"), asPlainText: true)
            }
            let unchecked = await clears { copier, board in
                copier.copy(.text(FakeSecret.long), asPlainText: true)
                #expect(board.policies == [.explicitCopy(concealed: true)])
            }
            let others: [Int] = [newer, clean, unchecked]
            #expect(others == [0, 0, 0])
        }

        /// Reads the pasteboard the way a transform or a snippet does.
        private func readText(
            _ copier: SecretAwareCopier
        ) async -> ClipboardTransformInput.Outcome {
            await copier.readText(
                types: { [board] in Set(board.policies.last?.markerTypes ?? []) },
                readString: { [board] in board.writes.last?.content.plainText },
                exceptions: .default)
        }

        @Test("Reading a long copy waits for its check, which still refuses a secret")
        func readingDuringCheck() async {
            let copier = makeCopier()
            copier.copy(.text(FakeSecret.longText), asPlainText: true)
            #expect(await readText(copier) == .text(FakeSecret.longText))

            copier.copy(.text(FakeSecret.long), asPlainText: true)
            #expect(await readText(copier) == .refused(.protectedType))
        }

        @Test("Reading does not wait for text too large to use")
        func readingHugeText() async {
            let copier = makeCopier()
            let huge = String(repeating: "word ", count: TextRecipeExecutor.maximumUTF8Bytes / 4)
            copier.copy(.text(huge), asPlainText: true)
            #expect(await readText(copier) == .refused(.tooLarge))
            #expect(board.writes.count == 1, "still being checked")
            copier.copy(.text("later"), asPlainText: true)
        }

        @Test("Only the text itself counts toward the size limit, not its parts again")
        func readingLongMergedText() async throws {
            let half = String(repeating: "word ", count: TextRecipeExecutor.maximumUTF8Bytes / 16)
            let (text, parts) = try #require(ClipParts.join([half, half], separator: .newline))
            let bytes = text.utf8.count
            #expect(bytes < TextRecipeExecutor.maximumUTF8Bytes)
            #expect(bytes * 2 > TextRecipeExecutor.maximumUTF8Bytes)
            let copier = SecretAwareCopier(
                writer: board, conceals: { { _ in false } }, onSecret: { _ in })
            copier.copy(.text(text), parts: parts.split(text) ?? [], asPlainText: true)
            #expect(await copier.waitForCheck(maximumBytes: TextRecipeExecutor.maximumUTF8Bytes))
            #expect(board.writes.count == 2, "checked, then an ordinary copy")
        }

        @Test("Something copied while a read waits is not read in its place")
        func clipboardChangedDuringRead() async {
            let copier = SecretAwareCopier(
                writer: board,
                conceals: { [board] in
                    { _ in
                        board.copyElsewhere()
                        return false
                    }
                }, onSecret: { _ in })
            copier.copy(.text(FakeSecret.longText), asPlainText: true)
            #expect(await readText(copier) == .refused(.changed))
        }

        @Test("A copy from another app during a write is never taken for Gancho's own")
        func anotherAppDuringWrite() {
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            let writer = SystemPasteboardWriter(
                pasteboardName: pasteboard.name,
                prepare: { board, options in
                    let written = board.prepareForNewContents(with: options)
                    board.clearContents()
                    return written
                })
            let written = writer.write(.text("mine"), asPlainText: true)
            #expect(written != pasteboard.changeCount)
            pasteboard.clearContents()
            pasteboard.setString("theirs", forType: .string)
            writer.clear(ifUnchangedSince: written)
            #expect(pasteboard.string(forType: .string) == "theirs")
        }

        @Test(
            "Filling the pasteboard is one change, so the write's own count stays current",
            arguments: [
                ClipContent.text("note"), .binary(data: Data([1]), typeIdentifier: "public.png"),
                .fileReferences(["/tmp/a", "/tmp/b"])
            ])
        func writeIsOneChange(content: ClipContent) {
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            let writer = SystemPasteboardWriter(pasteboardName: pasteboard.name)
            let written = writer.write(
                content, asPlainText: false, policy: .explicitCopy(concealed: true))
            #expect(written == pasteboard.changeCount)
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
                        return board.prepareForNewContents(with: options)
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

        private func pasteService(poster: any KeyEventPosting = SilentPoster()) -> PasteBackService
        {
            PasteBackService(
                copier: copier, poster: poster, keyCodeForV: { 9 }, isAccessibilityTrusted: { true }
            )
        }

        @Test("Pasting an unflagged secret, or a merged clip with a secret part, conceals it")
        func pasteUnflaggedSecret() async throws {
            pasteService().paste(.text(FakeSecret.jwt))
            let merged = try await merge()
            pasteService().paste(.text(merged.text), parts: merged.item.parts)
            pasteService().paste(.text("lunch at noon"))
            #expect(
                board.policies == [
                    .pasteBack(concealed: true), .pasteBack(concealed: true), .pasteBack()
                ])
        }

        /// Records how many writes came before ⌘V.
        private final class OrderPoster: KeyEventPosting {
            let board: FakePasteboard
            let writesBefore = Mutex<[Int]>([])
            init(board: FakePasteboard) { self.board = board }
            func postCommandKey(keyCode: CGKeyCode) {
                writesBefore.withLock { $0.append(board.writes.count) }
            }
            func postKey(keyCode: CGKeyCode) {}
        }

        @Test(
            "A long paste goes out concealed at once; only clean text loses the marker",
            arguments: [true, false])
        func pasteLongText(isSecret: Bool) async {
            let poster = OrderPoster(board: board)
            let text = isSecret ? FakeSecret.long : FakeSecret.longText
            let pasted = ContinuousClock.now
            pasteService(poster: poster).paste(.text(text))
            #expect(poster.writesBefore.withLock { $0 } == [1])
            #expect(board.policies == [.pasteBack(concealed: true)])

            await copier.check?.value
            #expect(
                board.policies == [.pasteBack(concealed: true)]
                    + (isSecret ? [] : [.pasteBack()]))
            #expect(
                isSecret || pasted.duration(to: .now) >= PasteBackService.readingTime,
                "the target app may still be reading")
            copier.clearSecretBeforeQuitting()
            board.finish()
            var clears = 0
            for await _ in board.clears { clears += 1 }
            #expect(clears == (isSecret ? 1 : 0))
        }

        /// One paste per clip, all asked for at once, while `front` is in front.
        private func pasteAll(
            _ clips: [(text: String, parts: ClipParts?)], poster: OrderPoster,
            front: @escaping @MainActor () -> String?
        ) async -> [PasteBackOutcome?] {
            let service = pasteService(poster: poster)
            let pastes = clips.map { clip in
                Task {
                    await service.pasteIntoFrontApp(
                        .text(clip.text), asPlainText: false, concealed: nil, parts: clip.parts,
                        currentTarget: front)
                }
            }
            var outcomes: [PasteBackOutcome?] = []
            for paste in pastes { outcomes.append(await paste.value) }
            return outcomes
        }

        @Test("Only clean text is pasted into iPhone Mirroring, checked first and in order")
        func pasteIntoMirroring() async throws {
            let merged = try await merge()
            let poster = OrderPoster(board: board)
            let outcomes = await pasteAll(
                [
                    (FakeSecret.longText, nil), (FakeSecret.long, nil), (FakeSecret.jwt, nil),
                    (merged.text, merged.item.parts), ("lunch at noon", nil)
                ], poster: poster
            ) { PasteboardWritePolicy.iPhoneMirroringBundleID }
            #expect(
                outcomes == [
                    .pasted, .secretNotPasted, .secretNotPasted, .secretNotPasted, .pasted
                ])
            #expect(
                board.writes == [
                    .init(content: .text(FakeSecret.longText), policy: .explicitCopy()),
                    .init(content: .text("lunch at noon"), policy: .explicitCopy())
                ])
            #expect(poster.writesBefore.withLock { $0 } == [1, 2], "one ⌘V per clean paste")
        }

        @Test("The next paste into iPhone Mirroring waits until the last one was read")
        func pasteGapInMirroring() async {
            let (released, release) = AsyncStream<Void>.makeStream()
            let poster = OrderPoster(board: board)
            var waits: [(writes: Int, duration: Duration)] = []
            let service = PasteBackService(
                copier: copier, poster: poster, keyCodeForV: { 9 },
                isAccessibilityTrusted: { true },
                sleep: { [board] in
                    waits.append((board.writes.count, $0))
                    for await _ in released {}
                })
            let pastes = [FakeSecret.longText, "lunch at noon"].map { text in
                Task {
                    await service.pasteIntoFrontApp(
                        .text(text), asPlainText: false, concealed: nil, parts: nil
                    ) { PasteboardWritePolicy.iPhoneMirroringBundleID }
                }
            }

            #expect(await pastes[0].value == .pasted, "its own result does not wait")
            while waits.isEmpty, board.writes.count == 1 { await Task.yield() }
            // A longer check than the second paste's: it would have gone out by now.
            _ = await copier.isSecret(.text(FakeSecret.longText), parts: [])
            #expect(waits.map(\.writes) == [1])
            #expect(waits.map(\.duration) == [PasteBackService.readingTime])
            #expect(poster.writesBefore.withLock { $0 } == [1])

            release.finish()
            #expect(await pastes[1].value == .pasted)
            #expect(poster.writesBefore.withLock { $0 } == [1, 2])
        }

        @Test("A long paste into any other app never waits for the check")
        func pasteIntoAnotherApp() async {
            let poster = OrderPoster(board: board)
            let outcome = await pasteService(poster: poster).pasteIntoFrontApp(
                .text(FakeSecret.longText), asPlainText: false, concealed: nil, parts: nil
            ) { "com.apple.TextEdit" }
            #expect(outcome == .pasted)
            #expect(board.policies == [.pasteBack(concealed: true)], "written before the check")
            #expect(poster.writesBefore.withLock { $0 } == [1])
        }

        @Test("Nothing is pasted once iPhone Mirroring is no longer in front after the check")
        func leavingMirroringDuringTheCheck() async {
            var front: String? = PasteboardWritePolicy.iPhoneMirroringBundleID
            let poster = OrderPoster(board: board)
            let outcomes = await pasteAll([(FakeSecret.longText, nil)], poster: poster) {
                defer { front = nil }
                return front
            }
            #expect(outcomes == [nil])
            #expect(board.writes.isEmpty)
            #expect(poster.writesBefore.withLock { $0.isEmpty })
        }

        // MARK: Merged clips

        /// Two copies merged the way the app does it; only the second part, on
        /// its own, reads as a secret.
        private func merge() async throws -> (item: ClipItem, text: String) {
            let target = try await save("Deploy notes")
            let outcome = await ClipMergeWorkflow().merge(
                FakeSecret.password, into: target.id, discarding: nil, store: store,
                deletion: { _ in }, engine: NoopSyncEngine())
            guard case .merged(let item, let text, _) = outcome else {
                throw MergeRefused()
            }
            #expect(!SensitiveDataDetector().shouldConceal(text), "only the part shows it")
            return (item, text)
        }
        private struct MergeRefused: Error {}

        @Test("A merged clip from history fills a snippet only if none of its parts is a secret")
        func mergedHistoryPlaceholder() async throws {
            _ = try await merge()
            let clip = try #require(try await store.historyTextForSnippet(offset: 0))
            #expect(clip.parts != nil)
            #expect(ClipboardTransformInput.historyValue(clip.text, parts: clip.parts) == nil)

            let (text, parts) = try #require(
                ClipParts.join(["Deploy notes", "lunch at noon"], separator: .newline))
            #expect(ClipboardTransformInput.historyValue(text, parts: parts) == text)
        }

        @Test("Copying an unsaved edit of a merged clip")
        func editedMergedCopy() async throws {
            let (item, text) = try await merge()
            var draft = SnippetDraft(snippetID: item.id, stored: .init(body: text))
            draft.edited.body = "Deploy notes v2\n" + FakeSecret.password
            let parts = try #require(
                item.parts?.kept(from: draft.stored.body, in: draft.edited.body))
            #expect(
                copier.copy(.text(draft.edited.body), parts: parts, asPlainText: true) == .secret)
        }

        @Test("Copying a merged clip")
        func mergedCopy() async throws {
            #expect(await copyClip(try merge().item) == .secret)
        }

        @Test("Combining a merged clip with another")
        func mergedCombinedText() async throws {
            let ids = [try await merge().item.id, try await save("lunch at noon").id]
            let parts = try await CombinedTextService().load(ids: ids, from: store)
            let outcome = try await CombinedTextCopy.perform(
                expected: parts, separator: "\n\n", from: store, copier: copier,
                isAllowed: { true })
            #expect(outcome == .copied)
            #expect(board.policies == [.explicitCopy(concealed: true)])
        }

        @Test("Sharing a merged clip as selected context")
        func mergedSelectedContext() async throws {
            let parts = try await CombinedTextService().load(
                ids: [merge().item.id], from: store)
            let outcome = try await SelectedContextDelivery.copy(
                expected: parts, from: store, copier: copier, isAllowed: { true })
            #expect(outcome == .delivered)
            #expect(board.policies == [.explicitCopy(concealed: true)])
        }

        @Test("A merged clip's part is found in what a transform made of the clip")
        func mergedTransforms() async throws {
            let (item, text) = try await merge()
            let parts = try #require(item.parts?.split(text))
            for transform in [PasteTransform.plainText, .singleLine, .sortLines, .trimmed] {
                let kept = ClipParts.kept(parts, in: transform.apply(to: text))
                #expect(kept == parts, "\(transform)")
            }
            #expect(
                ClipParts.kept([" padded ", "gone", " "], in: "[padded]") == ["padded"])
            #expect(ClipParts.kept(parts, in: PasteTransform.sha256Hex.apply(to: text)).isEmpty)
        }

        @Test("A recipe's result is checked for the parts, as they were and as it left them")
        func mergedRecipe() async throws {
            let (item, _) = try await merge()
            let part = try #require(
                try await CombinedTextService().load(ids: [item.id], from: store).first)
            let text = try #require(part.text)
            for (transform, expected) in [
                (PasteTransform.singleLine, ["Deploy notes", FakeSecret.password]),
                (.uppercase, ["DEPLOY NOTES", FakeSecret.password.uppercased()])
            ] {
                let recipe = TextRecipe(
                    name: "r", steps: [TextActionStep(actionID: "transform.\(transform.rawValue)")])
                let result = try await TextRecipeExecutor().run(recipe, on: text)
                #expect(Set(await part.keptTexts(in: result, by: recipe)) == Set(expected))
            }
        }
    }

    private struct SilentPoster: KeyEventPosting {
        func postCommandKey(keyCode: CGKeyCode) {}
        func postKey(keyCode: CGKeyCode) {}
    }
#endif
