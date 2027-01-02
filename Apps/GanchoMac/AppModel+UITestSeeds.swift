import AppKit
import ClipboardCore
import Foundation
import GanchoAppCore
import GanchoDesign
import GanchoKit

/// Deterministic UI-test fixtures, kept out of the production composition-root
/// initializer. Every helper independently requires its `-seed-*` launch
/// argument (and, for the durable ones, the throwaway-store argument) before it
/// writes anything, so a normal launch is a byte-for-byte no-op and a real
/// user's history is never touched. Mirrors `IOSAppModel+UITestSeeds`.
extension AppModel {
    /// Exercise monitor lifecycle without collecting unrelated desktop content.
    /// The isolation hook cannot replace the reader of a production store.
    static func pasteboardReaderForLaunch() -> any PasteboardReading {
        #if DEBUG
            if CommandLine.arguments.contains("-isolate-ui-test-system-clipboard"),
                StoreBootstrap.request() != .production
            {
                return UITestEmptyPasteboardReader()
            }
        #endif
        return NSPasteboardReader()
    }

    /// `-simulate-screen-share <App>` stands in for a share, so UI tests reach
    /// the share state without a conferencing app. Debug only.
    static func sharingAppForLaunch(detector: ScreenShareDetector) -> String? {
        #if DEBUG
            if let flag = CommandLine.arguments.firstIndex(of: "-simulate-screen-share"),
                CommandLine.arguments.indices.contains(flag + 1)
            {
                return CommandLine.arguments[flag + 1]
            }
        #endif
        return detector.sharingAppName()
    }

    /// Runs the denylist fixture synchronously, starts every other requested
    /// `-seed-*` fixture, and returns the tasks the `-open-panel-on-launch` flow
    /// awaits before showing the panel. A normal launch returns an empty array.
    func seedUITestFixturesIfRequested() -> [Task<Void, Never>] {
        seedDenylistEntryIfRequested()
        return [
            seedSampleClipsIfRequested(),
            seedSampleBoardsIfRequested(),
            seedPanelReproIfRequested(),
            seedSourceAppsIfRequested(),
            seedReuseSuggestionIfRequested(),
            seedClipEditingIfRequested(),
            seedDevActionChainingIfRequested(),
            seedMarkdownTableIfRequested(),
            seedVisualLibraryIfRequested(),
            seedPeekLinkIfRequested(),
            seedPeekSecretIfRequested(),
            seedPeekFalsePositiveSecretIfRequested(),
            seedPeekMultiSecretIfRequested(),
            seedSnippetsIfRequested(),
            seedUnflaggedSecretIfRequested(),
            seedManualOCRIfRequested(),
            seedRecognizedTextImageIfRequested(),
            seedMultiFileDragIfRequested(),
            seedPrivateActivityReceiptIfRequested(),
            seedUpNextIfRequested(),
            seedDoubleCopyIfRequested(),
            seedCopyActionsIfRequested(),
            seedContextSessionIfRequested(),
            seedSnippetSuggestionsIfRequested(),
            seedPanelSectionsIfRequested(),
            seedCompactDensityClipsIfRequested(),
            seedMovePastedClipsIfRequested(),
            seedQuickOpenClipsIfRequested(),
            seedMarketingShowcaseIfRequested()
        ].compactMap { $0 }
    }

    /// UI-test hook: more rows than fit, under Pinned and date headers.
    /// `-seed-panel-short-section` fixes the date sections instead of letting
    /// the calendar choose them (see `panelSectionDates`).
    private func seedPanelSectionsIfRequested() -> Task<Void, Never>? {
        #if DEBUG
            guard CommandLine.arguments.contains("-seed-panel-sections"),
                CommandLine.arguments.contains("-use-temp-durable-store"), let fullStore
            else { return nil }
            let shortSection = CommandLine.arguments.contains("-seed-panel-short-section")
            return Task {
                let dates = Self.panelSectionDates(now: Date(), shortSection: shortSection)
                for (index, createdAt) in dates.enumerated() {
                    let text = String(format: "Panel clip %02d", index)
                    _ = try? await fullStore.insert(
                        ClipItem(
                            createdAt: createdAt, preview: text,
                            contentHash: "panel-section-\(index)", isPinned: index < 2),
                        content: .text(text))
                }
                await refreshRecents()
            }
        #else
            return nil
        #endif
    }

    /// UI-test hook: seeds 120 diverse same-day clips into a throwaway durable
    /// store, enough to fill a compact viewport and scroll well past it.
    private func seedCompactDensityClipsIfRequested() -> Task<Void, Never>? {
        #if DEBUG
            guard CommandLine.arguments.contains("-seed-compact-density-clips"),
                CommandLine.arguments.contains("-use-temp-durable-store"), let fullStore
            else { return nil }
            return Task {
                let now = Date()
                let startOfToday = Calendar.current.startOfDay(for: now)
                let count = 120
                let latest = max(now, startOfToday.addingTimeInterval(TimeInterval(count)))
                let step = min(30.0, latest.timeIntervalSince(startOfToday) / Double(count))
                for index in 0..<count {
                    let createdAt = latest.addingTimeInterval(-TimeInterval(index) * step)
                    let label = String(format: "Density clip %02d", index)
                    let kind: ClipContentKind
                    let preview: String
                    switch index % 4 {
                    case 1:
                        kind = .url
                        preview = "https://gancho.app/clips/\(index)"
                    case 2:
                        kind = .code
                        preview = "let densityClip\(index) = \(index)"
                    case 3:
                        kind = .color
                        preview = "#34C759"
                    default:
                        kind = .text
                        preview = label
                    }
                    let item = ClipItem(
                        createdAt: createdAt, kind: kind,
                        title: kind == .color ? label : "",
                        preview: preview,
                        contentHash: "compact-density-\(index)",
                        sourceAppBundleID: index.isMultiple(of: 2)
                            ? "com.apple.Safari" : "com.apple.dt.Xcode")
                    _ = try? await fullStore.insert(item, content: .text(preview))
                }
                await refreshRecents()
            }
        #else
            return nil
        #endif
    }

    /// Capture times for the 16 section rows, newest first. Rows 0–7 are
    /// minutes old (0–1 pinned, 2–7 Today). By default rows 8–15 are 8 to 15
    /// days old, so the calendar decides how they split between This month and
    /// Last month. With `shortSection`, rows 8–10 are always Last month and rows
    /// 11–15 always Older: the three-and-five split that froze the panel on the
    /// 11th of the month, when the default dates fall that way.
    nonisolated static func panelSectionDates(
        now: Date, shortSection: Bool, calendar: Calendar = .current
    ) -> [Date] {
        func noon(monthsBack months: Int) -> Date {
            let day = calendar.date(byAdding: .month, value: -months, to: now) ?? now
            return calendar.date(byAdding: .hour, value: 12, to: calendar.startOfDay(for: day))
                ?? day
        }
        return (0..<16).map { index -> Date in
            let minutes = TimeInterval(index) * 60
            switch index {
            case ..<8: return now.addingTimeInterval(-minutes)
            case ..<11 where shortSection: return noon(monthsBack: 1).addingTimeInterval(-minutes)
            case _ where shortSection: return noon(monthsBack: 36).addingTimeInterval(-minutes)
            default: return now.addingTimeInterval(-TimeInterval(index) * 86_400)
            }
        }
    }

    /// UI-test hook: two clips that earned a suggestion, one that hasn't, and a
    /// secret used more than any of them.
    private func seedSnippetSuggestionsIfRequested() -> Task<Void, Never>? {
        #if DEBUG
            guard CommandLine.arguments.contains("-seed-snippet-suggestions"),
                CommandLine.arguments.contains("-use-temp-durable-store"), let fullStore
            else { return nil }
            let clips: [(String, Int, Bool)] = [
                ("Cra. 43A #1-50, Envigado", 5, false),
                ("Thanks for reaching out", 3, false),
                ("One use short", 2, false),
                ("Seeded secret", 9, true)
            ]
            return Task {
                for (text, uses, isSensitive) in clips {
                    let item = ClipItem(
                        preview: text, contentHash: "ui-suggestion-\(text)",
                        isSensitive: isSensitive, uses: uses)
                    _ = try? await fullStore.insert(item, content: .text(text))
                }
                await refreshRecents()
                notifyStoreChanged()
            }
        #else
            return nil
        #endif
    }

    /// UI-test hook: a work session, copied within four minutes an hour ago,
    /// and one clip from an hour before it, for Jump to context.
    private func seedContextSessionIfRequested() -> Task<Void, Never>? {
        #if DEBUG
            guard CommandLine.arguments.contains("-seed-context-session"),
                CommandLine.arguments.contains("-use-temp-durable-store"), let fullStore
            else { return nil }
            let start = Date.now.addingTimeInterval(-3_600)
            // Seconds from the session start.
            let session: [(TimeInterval, ClipContentKind, String)] = [
                (-3_600, .text, "Lunch order for the team"),
                (0, .url, "https://developer.apple.com/documentation/appkit"),
                (60, .text, "NSPanel · floating, non-activating"),
                (90, .code, "panel.becomesKeyOnlyIfNeeded = true"),
                (150, .text, "Fix: panel steals focus in full screen"),
                (210, .url, "https://gancho.app/docs/panel")
            ]
            return Task {
                for (offset, kind, text) in session {
                    let item = ClipItem(
                        createdAt: start.addingTimeInterval(offset), kind: kind, preview: text,
                        contentHash: "context-\(text)")
                    _ = try? await fullStore.insert(item, content: .text(text))
                }
                await refreshRecents()
            }
        #else
            return nil
        #endif
    }

    /// UI-test hook: seed a few KNOWN synthetic clips through the normal capture
    /// pipeline so the panel/history is deterministic for the automated flows.
    /// Strictly gated on BOTH the launch arg and the ephemeral store, so a real
    /// user's durable history is never touched and a normal launch (no arg) is a
    /// byte-for-byte no-op. The seed content is synthetic and non-secret.
    private func seedSampleClipsIfRequested() -> Task<Void, Never>? {
        guard CommandLine.arguments.contains("-seed-sample-clips"), storageIsEphemeral
        else { return nil }
        return Task {
            for capture in [
                PasteboardCapture(text: "seed alpha"),
                PasteboardCapture(text: "https://seed.example/one"),
                PasteboardCapture(text: "seed beta")
            ] {
                await ingest(capture)?.value
            }
        }
    }

    /// UI-test hook: `-seed-denylist-entry <bundle-id>` pre-adds one user
    /// denylist entry so `DenylistUITests` can verify the Settings row and
    /// the remove path with element clicks alone — synthesized typing isn't
    /// grantable on every runner. It requires an isolated test defaults suite,
    /// so a crash can never leave test data in a user's real preferences.
    private func seedDenylistEntryIfRequested() {
        #if DEBUG
            guard let index = CommandLine.arguments.firstIndex(of: "-seed-denylist-entry"),
                Self.uiTestDefaultsSuiteName() != nil,
                CommandLine.arguments.indices.contains(index + 1)
            else { return }
            addToDenylist(CommandLine.arguments[index + 1])
        #endif
    }

    /// Selects a disposable UserDefaults domain for UI tests. The prefix
    /// prevents a launch argument from ever clearing a normal preferences
    /// domain; each test supplies a unique UUID-backed suite name.
    static func defaultsForLaunch() -> UserDefaults {
        #if DEBUG
            guard let suiteName = uiTestDefaultsSuiteName(),
                let defaults = UserDefaults(suiteName: suiteName)
            else { return MacBuildIsolation.launchDefaults() }
            if !CommandLine.arguments.contains("-preserve-ui-test-defaults") {
                defaults.removePersistentDomain(forName: suiteName)
            }
            return defaults
        #else
            return .standard
        #endif
    }

    #if DEBUG
        static func uiTestDefaultsSuiteName() -> String? {
            guard let index = CommandLine.arguments.firstIndex(of: "-ui-test-defaults-suite"),
                CommandLine.arguments.indices.contains(index + 1)
            else { return nil }
            let suiteName = CommandLine.arguments[index + 1]
            guard suiteName.hasPrefix("com.johnny4young.gancho.uitests.") else { return nil }
            return suiteName
        }
    #endif

    /// UI-test hook: seed exactly `PinLimits.freeMaxPinboards` known boards into a
    /// THROWAWAY durable store so an automated flow can create ONE more and hit
    /// the free-tier paywall deterministically. Gated on BOTH `-seed-sample-boards`
    /// and `-use-temp-durable-store` (never a real store), so a normal launch is a
    /// no-op and the user's boards are never touched. Seeds sequentially so the
    /// board count is exact when the test creates the next one.
    private func seedSampleBoardsIfRequested() -> Task<Void, Never>? {
        guard CommandLine.arguments.contains("-seed-sample-boards"),
            CommandLine.arguments.contains("-use-temp-durable-store"),
            let fullStore
        else { return nil }
        return Task {
            let palette = BoardIdentityColor.allCases
            for i in 1...PinLimits.freeMaxPinboards {
                guard
                    let board = try? await fullStore.createPinboard(
                        name: "Seed board \(i)", sfSymbol: "square.stack")
                else { continue }
                // Automatic colors come from the random id; snapshots need fixed ones.
                try? await fullStore.updateBoardIdentity(
                    id: board.id, colorHex: palette[(i - 1) % palette.count].rawValue, emoji: nil)
            }
            await refreshBoards()
        }
    }

    /// UI-test hook: two synthetic snippets in a throwaway durable store so the
    /// Library editor can be exercised without promoting real history.
    private func seedSnippetsIfRequested() -> Task<Void, Never>? {
        guard CommandLine.arguments.contains("-seed-snippets"),
            CommandLine.arguments.contains("-use-temp-durable-store"),
            let fullStore
        else { return nil }
        var greetingBody = "Hello {name}, thanks for writing."
        #if DEBUG
            if CommandLine.arguments.contains("-seed-many-snippet-fields"),
                Self.uiTestDefaultsSuiteName() != nil
            {
                greetingBody = (1...20).map { "{field\($0)}" }.joined(separator: "\n")
            }
            if CommandLine.arguments.contains("-seed-snippet-placeholders") {
                greetingBody = """
                    Hi {name}, as promised:
                    {clipboard | trim}
                    I will check back on {date +2d}.
                    {cursor}
                    """
            }
        #endif
        let body = greetingBody
        return Task {
            for (title, keyword, body) in [
                ("Seed greeting", "hi", body),
                ("Seed sign-off", "bye", "Best regards,\nGancho")
            ] {
                let item = ClipItem(
                    title: title, preview: body, contentHash: ClipItem.hash(of: body, kind: .text))
                guard (try? await fullStore.insert(item, content: .text(body))) != nil else {
                    continue
                }
                try? await fullStore.promoteToSnippet(id: item.id, title: title)
                try? await fullStore.setKeyword(id: item.id, keyword: keyword)
            }
        }
    }

    /// UI-test hook: seed source-app metadata into a throwaway durable store so
    /// the filter can be exercised without reading or mutating real history.
    /// Both launch arguments are required; all payloads are synthetic.
    private func seedSourceAppsIfRequested() -> Task<Void, Never>? {
        guard CommandLine.arguments.contains("-seed-source-apps"),
            CommandLine.arguments.contains("-use-temp-durable-store"),
            let fullStore
        else { return nil }
        return Task {
            let entries: [(text: String, app: String, kind: ClipContentKind)] = [
                ("Safari source alpha", "com.apple.Safari", .text),
                ("Safari source link", "com.apple.Safari", .url),
                ("Xcode source sample", "com.apple.dt.Xcode", .code)
            ]
            let identifiers = [
                "00000000-0000-4000-8000-000000000101",
                "00000000-0000-4000-8000-000000000102",
                "00000000-0000-4000-8000-000000000103"
            ]
            for (index, entry) in entries.enumerated() {
                guard let id = UUID(uuidString: identifiers[index]) else { return }
                let item = ClipItem(
                    id: id,
                    createdAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(index)),
                    kind: entry.kind, preview: entry.text,
                    contentHash: "ui-source-\(index)", sourceAppBundleID: entry.app)
                _ = try? await fullStore.insert(item, content: .text(entry.text))
            }
            await refreshRecents()
        }
    }

    #if DEBUG
        /// Exact pixels: a lockFocus image would follow the display's backing scale.
        private static func visualLibrarySeedPNG(scaleFixture: Bool) -> Data? {
            let size =
                scaleFixture ? NSSize(width: 2048, height: 1024) : NSSize(width: 600, height: 300)
            let pixelsPerPoint = scaleFixture ? 1 : 2
            guard
                let bitmap = NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: Int(size.width) * pixelsPerPoint,
                    pixelsHigh: Int(size.height) * pixelsPerPoint, bitsPerSample: 8,
                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
            else { return nil }
            // Before the context: it takes its scale from the rep's size.
            bitmap.size = size
            guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            NSColor.systemTeal.setFill()
            NSRect(origin: .zero, size: size).fill()
            NSColor.systemOrange.setFill()
            NSBezierPath(ovalIn: NSRect(x: 200, y: 50, width: 200, height: 200)).fill()
            NSGraphicsContext.restoreGraphicsState()
            return bitmap.representation(using: .png, properties: [:])
        }
    #endif

    /// Synthetic media only, isolated from real history and capture.
    private func seedVisualLibraryIfRequested() -> Task<Void, Never>? {
        #if DEBUG
            guard CommandLine.arguments.contains("-seed-visual-library"),
                CommandLine.arguments.contains("-use-temp-durable-store"), let fullStore
            else { return nil }
            return Task {
                let scaleFixture = CommandLine.arguments.contains("-seed-visual-library-scale")
                guard let data = Self.visualLibrarySeedPNG(scaleFixture: scaleFixture) else {
                    return
                }
                if scaleFixture {
                    for index in 0..<2_000 {
                        let item = ClipItem(
                            createdAt: Date(timeIntervalSince1970: 1_800_000_000 - Double(index)),
                            kind: .image, title: "Synthetic scale image \(index)",
                            contentHash: "library-scale-\(index)")
                        _ = try? await fullStore.insert(
                            item, content: .binary(data: data, typeIdentifier: "public.png"))
                    }
                    await refreshRecents()
                    return
                }
                // Seconds apart, so the order holds against the concurrent link seed.
                let now = Date()
                for item in [
                    ClipItem(
                        createdAt: now.addingTimeInterval(-3), kind: .image,
                        title: "Synthetic landscape", contentHash: "library-image"),
                    ClipItem(
                        createdAt: now.addingTimeInterval(-4), kind: .image,
                        title: "Hidden fixture title", contentHash: "library-protected",
                        isSensitive: true)
                ] {
                    _ = try? await fullStore.insert(
                        item, content: .binary(data: data, typeIdentifier: "public.png"))
                }
                let color = ClipItem(
                    createdAt: now.addingTimeInterval(-1), kind: .color, title: "Ocean",
                    preview: "#008080", contentHash: "library-color")
                _ = try? await fullStore.insert(color, content: .text("#008080"))
                let code = ClipItem(
                    createdAt: now, kind: .code, title: "Example",
                    preview: "let greeting = \"Hello\"", contentHash: "library-code")
                _ = try? await fullStore.insert(code, content: .text(code.preview))
                await seedLibraryExtras(pinning: code, store: fullStore, now: now)
                await refreshRecents()
                seedPasteStackIfRequested([code, color])
            }
        #else
            return nil
        #endif
    }

    /// `-seed-visual-library-extras`: a link on a board, a masked secret and a
    /// pin, so one Library render shows every card part. No expiry, so no
    /// countdown ticks between runs.
    private func seedLibraryExtras(
        pinning pinned: ClipItem, store: any FullClipStore, now: Date
    ) async {
        #if DEBUG
            guard CommandLine.arguments.contains("-seed-visual-library-extras") else { return }
            let link = ClipItem(
                createdAt: now.addingTimeInterval(-2), kind: .url, title: "gancho repo",
                preview: "https://github.com/johnny4young/gancho",
                contentHash: "library-link", sourceAppBundleID: "com.apple.Safari")
            _ = try? await store.insert(link, content: .text(link.preview))
            let secret = ClipItem(
                createdAt: now.addingTimeInterval(-5), kind: .secret, preview: "●●●● 4Q2v",
                contentHash: "library-secret", sourceAppBundleID: "com.apple.Terminal",
                isSensitive: true)
            _ = try? await store.insert(secret, content: .text("synthetic-secret-4Q2v"))
            if let work = try? await store.createPinboard(name: "Work", sfSymbol: "square.stack") {
                try? await store.updateBoardIdentity(
                    id: work.id, colorHex: BoardIdentityColor.blue.rawValue, emoji: nil)
                try? await store.assign(clipID: link.id, toBoard: work.id)
            }
            try? await store.setPinned(id: pinned.id, true)
        #endif
    }

    /// `-seed-paste-stack`: clips waiting, for the menu's stack row.
    private func seedPasteStackIfRequested(_ clips: [ClipItem]) {
        #if DEBUG
            guard CommandLine.arguments.contains("-seed-paste-stack") else { return }
            pushToStack(clips)
        #endif
    }

    private func seedPeekLinkIfRequested() -> Task<Void, Never>? {
        #if DEBUG
            guard CommandLine.arguments.contains("-seed-peek-link"),
                CommandLine.arguments.contains("-use-temp-durable-store"), let fullStore
            else { return nil }
            return Task {
                let url = "https://www.example.com:8443/a%2Fb?q=a%26b#section-2"
                // Between the visual-library seed's Ocean and landscape rows.
                let item = ClipItem(
                    createdAt: Date().addingTimeInterval(-2), kind: .url, title: "Synthetic link",
                    preview: url, contentHash: "peek-link")
                _ = try? await fullStore.insert(item, content: .text(url))
                await refreshRecents()
            }
        #else
            return nil
        #endif
    }

    /// `-seed-peek-secret`: one fresh synthetic secret with nine and a half
    /// minutes left, for the peek's countdown, reveal and Delete now.
    private func seedPeekSecretIfRequested() -> Task<Void, Never>? {
        #if DEBUG
            guard CommandLine.arguments.contains("-seed-peek-secret"),
                CommandLine.arguments.contains("-use-temp-durable-store"), let fullStore
            else { return nil }
            return Task {
                let now = Date()
                let item = ClipItem(
                    createdAt: now.addingTimeInterval(-30), kind: .secret, preview: "●●●● 4Q2v",
                    contentHash: "peek-secret", sourceAppBundleID: "com.apple.Terminal",
                    isSensitive: true, expiresAt: now.addingTimeInterval(570))
                _ = try? await fullStore.insert(item, content: .text("synthetic-peek-secret-4Q2v"))
                await refreshRecents()
            }
        #else
            return nil
        #endif
    }

    /// `-seed-peek-false-positive-secret`: a bash script marked sensitive with
    /// a `DB_PASSWORD=` line so UI tests can verify the detected reason, the
    /// "Not a secret" demotion flow, and the persisted exception counter.
    private func seedPeekFalsePositiveSecretIfRequested() -> Task<Void, Never>? {
        #if DEBUG
            guard CommandLine.arguments.contains("-seed-peek-false-positive-secret"),
                CommandLine.arguments.contains("-use-temp-durable-store"), let fullStore
            else { return nil }
            return Task {
                let now = Date()
                let body = """
                    #!/usr/bin/env bash
                    set -euo pipefail
                    DB_PASSWORD=Sup3r$ecret!
                    echo "ready"
                    """
                let item = ClipItem(
                    createdAt: now.addingTimeInterval(-30), kind: .secret, preview: "●●●●",
                    contentHash: "peek-false-positive-secret",
                    sourceAppBundleID: "com.apple.Terminal",
                    isSensitive: true, expiresAt: now.addingTimeInterval(570))
                _ = try? await fullStore.insert(item, content: .text(body))
                await refreshRecents()
            }
        #else
            return nil
        #endif
    }

    /// UI-test hook: seed one synthetic clip at two uses so a double-click
    /// drives the real paste-back → atomic third-use → suggestion path. It is
    /// available only with the throwaway durable store.
    private func seedReuseSuggestionIfRequested() -> Task<Void, Never>? {
        guard CommandLine.arguments.contains("-seed-reuse-suggestion"),
            CommandLine.arguments.contains("-use-temp-durable-store"),
            let fullStore,
            let id = UUID(uuidString: "00000000-0000-4000-8000-000000000104")
        else { return nil }
        return Task {
            let item = ClipItem(
                id: id, preview: "Reusable standup update",
                contentHash: "mac-ui-reuse-suggestion", uses: 2)
            _ = try? await fullStore.insert(item, content: .text("Reusable standup update"))
            await refreshRecents()
        }
    }

    /// UI-test hook: one deterministic text clip for title/content editing and
    /// large-preview evidence. The throwaway durable-store guard prevents a
    /// normal launch from ever seeding user history.
    private func seedClipEditingIfRequested() -> Task<Void, Never>? {
        guard CommandLine.arguments.contains("-seed-clip-editing"),
            CommandLine.arguments.contains("-use-temp-durable-store"),
            let fullStore,
            let id = UUID(uuidString: "00000000-0000-4000-8000-000000000105")
        else { return nil }
        return Task {
            let item = ClipItem(
                id: id, preview: "Yesterday: fixed search",
                contentHash: "mac-ui-clip-editing")
            _ = try? await fullStore.insert(
                item,
                content: .text(
                    "Yesterday: fixed search\nToday: improve editing\nBlockers: none"))
            await refreshRecents()
        }
    }

    /// UI-test hook: one synthetic Base64-encoded JSON clip for sequential DevActions chaining.
    private func seedDevActionChainingIfRequested() -> Task<Void, Never>? {
        #if DEBUG
            guard CommandLine.arguments.contains("-seed-dev-action-chaining"),
                CommandLine.arguments.contains("-use-temp-durable-store"),
                let fullStore,
                let id = UUID(uuidString: "00000000-0000-4000-8000-000000000106")
            else { return nil }
            let payload = Data(#"{"b":2,"a":1}"#.utf8).base64EncodedString()
            return Task {
                let item = ClipItem(
                    id: id, kind: .text, title: "Encoded payload", preview: payload,
                    contentHash: "mac-ui-dev-action-chaining")
                _ = try? await fullStore.insert(item, content: .text(payload))
                await refreshRecents()
            }
        #else
            return nil
        #endif
    }

    /// UI-test hook: seed ONE synthetic image clip carrying known rendered text
    /// so the explicit OCR flow can be driven end to end with automatic OCR off.
    /// It writes a preference as well as the store, so it requires the isolated
    /// defaults suite too — without that guard it would switch off a real user's
    /// "searchable screenshots" in their own preferences domain.
    private func seedManualOCRIfRequested() -> Task<Void, Never>? {
        #if DEBUG
            guard CommandLine.arguments.contains("-seed-manual-ocr"),
                CommandLine.arguments.contains("-use-temp-durable-store"),
                Self.uiTestDefaultsSuiteName() != nil, let fullStore
            else { return nil }
            intelligence.searchableScreenshots = false
            // Three lines: two of prose and one link, so the entity chips have
            // something to find without a second fixture.
            let image = NSImage(size: NSSize(width: 640, height: 200))
            image.lockFocus()
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: 640, height: 200).fill()
            ("Hola Gancho\nTexto de una imagen\nhttps://gancho.app/docs" as NSString).draw(
                in: NSRect(x: 20, y: 20, width: 600, height: 160),
                withAttributes: [
                    .font: NSFont.systemFont(ofSize: 32), .foregroundColor: NSColor.black
                ])
            image.unlockFocus()
            guard let tiff = image.tiffRepresentation,
                let data = NSBitmapImageRep(data: tiff)?.representation(
                    using: .png, properties: [:])
            else { return nil }
            return Task {
                let item = ClipItem(
                    kind: .image, title: "OCR sample", preview: "Sample image",
                    contentHash: "manual-ocr-fixture")
                _ = try? await fullStore.insert(
                    item, content: .binary(data: data, typeIdentifier: "public.png"))
                await refreshRecents()
            }
        #else
            return nil
        #endif
    }

    /// UI-test hook: one synthetic image whose recognized text is stored directly,
    /// so selected-context review is deterministic without running Vision.
    /// Automatic OCR is switched off so nothing rewrites that text, which is why
    /// the isolated defaults suite is required too.
    private func seedRecognizedTextImageIfRequested() -> Task<Void, Never>? {
        #if DEBUG
            guard CommandLine.arguments.contains("-seed-recognized-text-image"),
                CommandLine.arguments.contains("-use-temp-durable-store"),
                Self.uiTestDefaultsSuiteName() != nil, let fullStore
            else { return nil }
            intelligence.searchableScreenshots = false
            let size = NSSize(width: 320, height: 120)
            let image = NSImage(size: size)
            image.lockFocus()
            NSColor.systemIndigo.setFill()
            NSRect(origin: .zero, size: size).fill()
            image.unlockFocus()
            guard let tiff = image.tiffRepresentation,
                let data = NSBitmapImageRep(data: tiff)?.representation(
                    using: .png, properties: [:])
            else { return nil }
            return Task {
                // Newer than the source-app fixtures, so it is the first row.
                let item = ClipItem(
                    createdAt: Date(timeIntervalSince1970: 1_800_000_010), kind: .image,
                    title: "Synthetic diagram", contentHash: "recognized-text-fixture")
                guard
                    (try? await fullStore.insert(
                        item, content: .binary(data: data, typeIdentifier: "public.png"))) != nil
                else { return }
                try? await fullStore.attachExtractedText(
                    id: item.id, text: "Synthetic queue between API and workers")
                await refreshRecents()
            }
        #else
            return nil
        #endif
    }

    /// UI-test hook: seed a THROWAWAY durable store with a few PINNED clips plus
    /// several same-day clips, so a UI test can assert the grouped panel render
    /// keeps exactly one row selected and hands each row a DISTINCT ⌘N shortcut —
    /// the pinned-first + date-bucket global-index math `PanelSearchModel` owns.
    /// Gated on BOTH `-seed-panel-repro` and `-use-temp-durable-store` (never a
    /// real store), so a normal launch is a no-op.
    private func seedPanelReproIfRequested() -> Task<Void, Never>? {
        guard CommandLine.arguments.contains("-seed-panel-repro"),
            CommandLine.arguments.contains("-use-temp-durable-store"),
            let fullStore
        else { return nil }
        // Fire-and-forget: AFTER the panel is on screen, capture several same-day
        // clips one at a time through the REAL ingest path, so each triggers a
        // live refresh while the grouped list is visible — the reported scenario
        // (a static seed rendered before open does NOT reproduce it).
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(900))
            for text in ["repro today A", "repro today B", "repro today C", "repro today D"] {
                ingest(PasteboardCapture(text: text))
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        // Awaited before the panel opens: the pinned section it sits above.
        return Task {
            var ids: [UUID] = []
            for text in ["repro pinned 1", "repro pinned 2", "repro pinned 3"] {
                let item = ClipItem(kind: .text, preview: text, contentHash: text)
                if let stored = try? await fullStore.insert(item, content: .text(text)) {
                    ids.append(stored.id)
                }
            }
            for id in ids { _ = try? await fullStore.setPinned(id: id, true) }
            await refreshRecents()
        }
    }

    /// UI-test hook: creates two harmless temporary files and one pinned clip
    /// that references both. The paired in-panel drop target can then verify
    /// that AppKit exposes two independent dragging items end to end.
    private func seedMultiFileDragIfRequested() -> Task<Void, Never>? {
        guard CommandLine.arguments.contains("-seed-multi-file-drag"),
            CommandLine.arguments.contains("-use-temp-durable-store"),
            let fullStore
        else { return nil }
        return Task {
            let directory = FileManager.default.temporaryDirectory
                .appending(path: "gancho-multi-file-drag-ui-test", directoryHint: .isDirectory)
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            let urls = ["alpha.txt", "beta.txt"].map { directory.appending(path: $0) }
            for (index, url) in urls.enumerated() {
                try? Data("Gancho drag file \(index + 1)".utf8).write(to: url)
            }
            let item = ClipItem(
                kind: .fileReference,
                title: "Two test files",
                preview: "alpha.txt + beta.txt",
                contentHash: "mac-ui-multi-file-drag")
            if let stored = try? await fullStore.insert(
                item, content: .fileReferences(urls.map(\.path)))
            {
                _ = try? await fullStore.setPinned(id: stored.id, true)
            }
            await refreshRecents()
        }
    }

    /// UI-test hook: a deterministic, content-free receipt in a throwaway
    /// durable store. Both arguments are required so the production database is
    /// never seeded even if a test-only flag leaks into a normal launch.
    private func seedPrivateActivityReceiptIfRequested() -> Task<Void, Never>? {
        guard CommandLine.arguments.contains("-seed-private-activity-receipt"),
            CommandLine.arguments.contains("-use-temp-durable-store"),
            let fullStore
        else { return nil }
        return Task {
            let now = Date()
            try? await fullStore.recordPrivateCapture(
                sourceAppBundleID: "com.apple.Safari", count: 12, at: now)
            try? await fullStore.recordPrivateReuse(
                targetAppBundleID: "com.apple.dt.Xcode", itemCount: 8, at: now)
            try? await fullStore.recordPrivateSkippedCapture(
                isProtected: false, count: 1, at: now)
            try? await fullStore.recordPrivateSkippedCapture(
                isProtected: true, count: 2, at: now)
            try? await fullStore.recordPrivateSensitiveExpiry(count: 1, at: now)
        }
    }

    /// UI-test hook: insert one synthetic sensitive clip created well before the
    /// sensitive lifetime into a THROWAWAY durable store, and nothing else. The
    /// pass that expires it is the one `scheduleRetention(after:)` starts at
    /// launch, which waits for this insert first — so a receipt entry is evidence
    /// that the scheduled pass ran, not that a test called it. Started from the
    /// composition root rather than the seed list for that ordering. Both launch
    /// arguments are required; the payload is synthetic and non-secret.
    func seedExpiredSensitiveClipIfRequested() -> Task<Void, Never>? {
        guard CommandLine.arguments.contains("-seed-expired-sensitive-clip"),
            CommandLine.arguments.contains("-use-temp-durable-store"),
            let fullStore
        else { return nil }
        return Task {
            let createdAt = Date().addingTimeInterval(-(retentionPolicy.sensitiveLifetime + 3_600))
            _ = try? await fullStore.insert(
                ClipItem(
                    createdAt: createdAt, updatedAt: createdAt,
                    title: "Seed expired secret", preview: "seed expired secret",
                    contentHash: "seed-expired-sensitive-clip", isSensitive: true),
                content: .text("seed expired secret"))
        }
    }
}

#if DEBUG
    private struct UITestEmptyPasteboardReader: PasteboardReading {
        func currentChangeCount() -> Int { 0 }
        func currentTypes() -> Set<String> { [] }
        func readPayload() -> PasteboardCapture.Payload? { nil }
    }
#endif
