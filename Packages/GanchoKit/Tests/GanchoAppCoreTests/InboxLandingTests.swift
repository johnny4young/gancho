import Foundation
import GanchoAI
import GanchoKit
import Synchronization
import Testing

@testable import ClipboardCore
@testable import GanchoAppCore

@Suite("Inbox landing — shared items show up before the app opens")
struct InboxLandingTests {
    private struct Fixture: ~Copyable {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "inbox-landing-\(UUID())")
        let inbox: SharedInbox

        init() {
            inbox = SharedInbox(
                directory: root.appendingPathComponent("inbox"),
                key: Data(repeating: 0xC3, count: 32))
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        /// Each call opens its own pool, as each process does.
        func store() throws -> GRDBClipboardStore {
            try GRDBClipboardStore(directory: root.appendingPathComponent("store"))
        }
    }

    private static let configuration = ClipIngestionCoordinator.Configuration(
        tier: .free, intelligence: .init())
    private static let syntheticSecret = "AKIA" + "IOSFODNN7EXAMPL2"
    private static let syntheticJWT =
        "eyJhbGciOiJIUzI1NiJ9" + ".eyJzdWIiOiJzeW50aGV0aWMifQ" + ".c3ludGhldGljLXNpZ25hdHVyZQ"

    @discardableResult
    private func land(
        _ inbox: SharedInbox, in store: any InboxClipIngesting, maxFileBytes: Int = .max,
        timeBudget: Duration = .seconds(60)
    ) async -> ClipIngestionCoordinator.Landing {
        await ClipIngestionCoordinator().landPending(
            from: inbox, maxFileBytes: maxFileBytes, timeBudget: timeBudget,
            configuration: Self.configuration, store: store)
    }

    private func discardSensitive(
        _ inbox: SharedInbox, in store: any InboxClipIngesting
    ) async throws -> ClipIngestionCoordinator.SensitiveClear {
        try await ClipIngestionCoordinator().discardSensitive(
            in: inbox, configuration: Self.configuration, store: store)
    }

    /// The app's own drain: commit, then remove the file.
    private func appDrain(
        _ inbox: SharedInbox, in store: GRDBClipboardStore
    ) async throws -> (report: SharedInboxDrainer.Report, inserted: Int) {
        let inserted = Mutex(0)
        let report = try await SharedInboxDrainer().drain(inbox) { delivery in
            let result = try await ClipIngestionCoordinator().ingestInbox(
                delivery, configuration: Self.configuration, store: store,
                syncEngine: NoopSyncEngine())
            if case .inserted = result { inserted.withLock { $0 += 1 } }
        }
        return (report, inserted.withLock { $0 })
    }

    @Test("A shared link is there for the keyboard, widgets and intents")
    func landedLinkIsReadable() async throws {
        let fixture = Fixture()
        try fixture.inbox.deposit(
            .init(capture: PasteboardCapture(text: "https://example.com/shared"), kind: .url))
        let store = try fixture.store()

        #expect(await land(fixture.inbox, in: store) == .init(landed: 1))

        #expect(try await store.search(KeyboardClips.query(), limit: 60).count == 1)
        #expect(try await store.items(offset: 0, limit: 3).count == 1)
        let urls = try await store.search(
            ClipSearchQuery(text: "", kinds: [.url], excludesSensitive: true), limit: 1)
        #expect(urls.count == 1)
        // Another process sees it was stored, so a list it read before is stale.
        #expect(await land(fixture.inbox, in: try fixture.store()) == .init(alreadyStored: 1))
        // The receipt answers without opening the file: here the key cannot.
        let sealed = SharedInbox(
            directory: fixture.root.appendingPathComponent("inbox"),
            key: Data(repeating: 1, count: 32))
        #expect(await land(sealed, in: store) == .init(alreadyStored: 1))
        #expect(try await store.count() == 1)
    }

    @Test("A landed file waits for the app, which finishes it without a second clip")
    func appFinishesLandedDelivery() async throws {
        let fixture = Fixture()
        let choices = SharedInbox.ShareChoices(title: "Synthetic title", isPinned: true)
        try fixture.inbox.deposit(
            .init(capture: PasteboardCapture(text: "synthetic"), kind: .text, choices: choices))
        await land(fixture.inbox, in: try fixture.store())
        #expect(try fixture.inbox.readPending().deliveries.map(\.prepared.choices) == [choices])

        // The landing process is gone; the app opens the same store later.
        let app = try fixture.store()
        let landed = try #require(try await app.items(offset: 0, limit: 1).first)
        let plan = ShareChoicesPlan(choices, existing: [], item: landed, isNew: false)
        #expect(plan.title == "Synthetic title")
        #expect(plan.pins)
        let drained = try await appDrain(fixture.inbox, in: app)
        #expect(drained.inserted == 0)
        #expect(drained.report.acknowledged == 1)
        #expect(try await app.count() == 1)
        #expect(try fixture.inbox.hasPendingFiles() == false)
    }

    @Test("Extensions and the app drain at once: nothing lost, nothing stored twice")
    func concurrentProcesses() async throws {
        let fixture = Fixture()
        for index in 0..<40 {
            try fixture.inbox.deposit(
                .init(capture: PasteboardCapture(text: "synthetic \(index)"), kind: .text))
        }
        let inbox = fixture.inbox
        let (app, keyboard, widget) = try (fixture.store(), fixture.store(), fixture.store())

        async let drained = appDrain(inbox, in: app)
        async let first = land(inbox, in: keyboard)
        async let second = land(inbox, in: widget)
        let racing = try await drained.inserted + first.landed + second.landed
        let rest = try await appDrain(inbox, in: app).inserted

        #expect(racing + rest == 40)
        #expect(try await app.count() == 40)
        #expect(try inbox.hasPendingFiles() == false)
    }

    /// Cancels its task as soon as the first item is stored, as a dismissed
    /// keyboard does.
    private struct CancellingStore: InboxClipIngesting {
        let base: GRDBClipboardStore

        func insertInboxDelivery(
            id: String, item: ClipItem, content: ClipContent?
        ) async throws -> InboxInsertResult {
            let result = try await base.insertInboxDelivery(id: id, item: item, content: content)
            withUnsafeCurrentTask { $0?.cancel() }
            return result
        }
        func discardInboxDelivery(id: String, of item: ClipItem) async throws -> Bool {
            let result = try await base.discardInboxDelivery(id: id, of: item)
            withUnsafeCurrentTask { $0?.cancel() }
            return result
        }
        func itemForInboxDelivery(id: String) async throws -> ClipItem? {
            try await base.itemForInboxDelivery(id: id)
        }
        func hasInboxDelivery(id: String) async throws -> Bool {
            try await base.hasInboxDelivery(id: id)
        }
        func pruneInboxReceipts(committedBefore date: Date) async throws -> Int { 0 }
    }

    @Test("A landing cut short reports what it stored, keeps every file and resumes")
    func cancelledLandingResumes() async throws {
        let fixture = Fixture()
        for index in 0..<3 {
            try fixture.inbox.deposit(
                .init(capture: PasteboardCapture(text: "synthetic \(index)"), kind: .text))
        }
        let (inbox, store) = (fixture.inbox, try fixture.store())
        let cutShort = Task { await land(inbox, in: CancellingStore(base: store)) }
        #expect(await cutShort.value == .init(landed: 1))
        #expect(try await store.count() == 1)
        #expect(try inbox.readPending().deliveries.count == 3)

        #expect(
            await land(inbox, in: try fixture.store()) == .init(landed: 2, alreadyStored: 1))
        #expect(try await store.count() == 3)
    }

    @Test("A landing out of time leaves the rest for later")
    func timeBudget() async throws {
        let fixture = Fixture()
        try fixture.inbox.deposit(.init(capture: PasteboardCapture(text: "synthetic"), kind: .text))
        #expect(await land(fixture.inbox, in: try fixture.store(), timeBudget: .zero) == .init())
        #expect(try fixture.inbox.hasPendingFiles())
    }

    @Test(
        "A protected item stays sealed until the app opens, so it cannot expire unseen",
        arguments: [syntheticSecret, syntheticJWT, "4111 1111 1111 1111"])
    func protectedItemsWait(text: String) async throws {
        let fixture = Fixture()
        try fixture.inbox.deposit(
            .init(
                capture: PasteboardCapture(text: text), kind: RuleClassifier().classify(text),
                choices: .init(boardIDs: [UUID()])))
        let store = try fixture.store()

        #expect(await land(fixture.inbox, in: store) == .init())
        #expect(try await store.count() == 0)
        #expect(try await appDrain(fixture.inbox, in: store).inserted == 1)
    }

    @Test("Clearing sensitive clips reaches a secret still in the inbox, and its file")
    func clearSensitiveReachesInbox() async throws {
        let fixture = Fixture()
        try fixture.inbox.deposit(.init(capture: PasteboardCapture(text: Self.syntheticSecret)))
        // What an app drain already holds in memory when the wipe starts.
        let inFlight = try #require(fixture.inbox.readPending().deliveries.first)
        try fixture.inbox.deposit(.init(capture: PasteboardCapture(text: "synthetic")))
        let store = try fixture.store()

        let cleared = try await discardSensitive(fixture.inbox, in: store)
        #expect(cleared.removed == 1)
        #expect(cleared.unchecked == 0)
        #expect(try await store.sensitiveCount() == 0)
        #expect(
            try fixture.inbox.readPending().deliveries.map(\.prepared.capture.textRepresentation)
                == ["synthetic"])
        let late = try await ClipIngestionCoordinator().ingestInbox(
            inFlight, configuration: Self.configuration, store: store, syncEngine: NoopSyncEngine())
        guard case .replayed(nil) = late else {
            Issue.record("a cleared secret must not come back")
            return
        }
        #expect(try await store.count() == 0)
    }

    @Test("A wipe cut short never leaves a shared secret in history")
    func interruptedClear() async throws {
        let fixture = Fixture()
        for suffix in ["2", "3"] {
            try fixture.inbox.deposit(
                .init(capture: PasteboardCapture(text: "AKIA" + "IOSFODNN7EXAMPL" + suffix)))
        }
        let (inbox, store) = (fixture.inbox, try fixture.store())
        let cutShort = Task { try await discardSensitive(inbox, in: CancellingStore(base: store)) }
        _ = await cutShort.result
        #expect(try await store.sensitiveCount() == 0)
        #expect(try inbox.hasPendingFiles())

        _ = try await discardSensitive(inbox, in: store)
        #expect(try await store.count() == 0)
        #expect(try inbox.hasPendingFiles() == false)
    }

    @Test("A secret also saved as plain text is left alone and counted as not checked")
    func plainCopyIsLeftAlone() async throws {
        let fixture = Fixture()
        let store = try fixture.store()
        var undetected = Self.configuration
        undetected.detectSecrets = false
        for text in [Self.syntheticSecret, "synthetic newer"] {
            _ = try await ClipIngestionCoordinator().ingest(
                PasteboardCapture(text: text), configuration: undetected, store: store,
                syncEngine: NoopSyncEngine())
        }
        let before = try await store.items(offset: 0, limit: 10)
        try fixture.inbox.deposit(.init(capture: PasteboardCapture(text: Self.syntheticSecret)))

        let cleared = try await discardSensitive(fixture.inbox, in: store)
        #expect(cleared.removed == 0)
        #expect(cleared.unchecked == 1)
        #expect(try await store.items(offset: 0, limit: 10) == before)
        #expect(try fixture.inbox.hasPendingFiles())
    }

    @Test("A delivery is announced once, even when it replays")
    func announcedOnce() throws {
        let suite = "inbox-announcements-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(InboxAnnouncements(defaults: defaults).claim("first"))
        #expect(!InboxAnnouncements(defaults: defaults).claim("first"))
        for index in 1..<InboxAnnouncements.limit {
            #expect(InboxAnnouncements(defaults: defaults).claim("\(index)"))
        }
        #expect(!InboxAnnouncements(defaults: defaults).claim("first"))
    }

    @Test("Clearing sensitive clips counts the files it could not check")
    func clearSensitiveCountsUnchecked() async throws {
        let fixture = Fixture()
        let directory = fixture.root.appendingPathComponent("inbox")
        try SharedInbox(directory: directory, key: Data(repeating: 1, count: 32))
            .deposit(PasteboardCapture(text: "synthetic other key"))
        try fixture.inbox.deposit(
            PasteboardCapture(
                text: String(repeating: "a", count: CaptureSizeLimits.defaultMaxTextBytes + 1)))
        #expect(try await discardSensitive(fixture.inbox, in: fixture.store()).unchecked == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 2)
    }

    @Test("An item that expired before the app finished it counts as gone")
    func expiredReplayIsGone() async throws {
        let fixture = Fixture()
        try fixture.inbox.deposit(.init(capture: PasteboardCapture(text: Self.syntheticSecret)))
        let delivery = try #require(fixture.inbox.readPending().deliveries.first)
        let store = try fixture.store()
        var expired = Self.configuration
        expired.sensitiveLifetime = -1
        for isReplay in [false, true] {
            let result = try await ClipIngestionCoordinator().ingestInbox(
                delivery, configuration: expired, store: store, syncEngine: NoopSyncEngine())
            if case .replayed(nil) = result { #expect(isReplay) } else { #expect(!isReplay) }
        }
    }

    @Test("Large, unreadable and malformed files stay for the app to report")
    func unusableFilesStay() async throws {
        let fixture = Fixture()
        let store = try fixture.store()
        try fixture.inbox.deposit(
            .init(capture: PasteboardCapture(text: String(repeating: "a", count: 4096))))
        let directory = fixture.root.appendingPathComponent("inbox")
        try SharedInbox(directory: directory, key: Data(repeating: 1, count: 32))
            .deposit(PasteboardCapture(text: "synthetic other key"))
        try Data("not a capture".utf8).write(to: directory.appendingPathComponent("bad.json"))

        #expect(await land(fixture.inbox, in: store, maxFileBytes: 1024) == .init())
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 3)
        #expect(await land(fixture.inbox, in: store) == .init(landed: 1))
    }
}
