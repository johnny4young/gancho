import AppKit
import ClipboardCore
import Foundation
import GanchoAppCore
import GanchoDesign
import GanchoKit

/// Rich, deterministic synthetic fixtures for marketing and documentation screenshots.
/// Gated behind `#if DEBUG`, `-seed-marketing-showcase`, and `-use-temp-durable-store`
/// so normal launches never touch user data.
extension AppModel {
    func seedMarketingShowcaseIfRequested() -> Task<Void, Never>? {
        #if DEBUG
            guard CommandLine.arguments.contains("-seed-marketing-showcase"),
                CommandLine.arguments.contains("-use-temp-durable-store"),
                let fullStore
            else { return nil }
            let seedStack = CommandLine.arguments.contains("-seed-marketing-stack")
            intelligence.searchableScreenshots = false
            return Task {
                let now = Date()
                let boards = await seedMarketingBoards(store: fullStore)
                let stackItems = await seedMarketingClips(
                    store: fullStore, boards: boards, now: now)
                await seedMarketingSnippets(store: fullStore, now: now)
                await seedMarketingSavedFilters()
                await seedMarketingPrivacyReceipt(store: fullStore, now: now)
                await refreshBoards()
                await refreshRecents()
                if seedStack, !stackItems.isEmpty {
                    pushToStack(stackItems)
                }
            }
        #else
            return nil
        #endif
    }

    #if DEBUG
        private struct MarketingBoards {
            let launch: UUID?
            let design: UUID?
            let shell: UUID?
        }

        private func seedMarketingBoards(store: any FullClipStore) async -> MarketingBoards {
            let specs: [(String, BoardIdentityColor, String)] = [
                ("Launch", .teal, "🚀"),
                ("Design", .orange, "🎨"),
                ("Shell", .blue, "💻")
            ]
            var ids: [UUID?] = []
            for (name, color, emoji) in specs {
                if let board = try? await store.createPinboard(name: name, sfSymbol: "square.stack")
                {
                    try? await store.updateBoardIdentity(
                        id: board.id, colorHex: color.rawValue, emoji: emoji)
                    ids.append(board.id)
                } else {
                    ids.append(nil)
                }
            }
            return MarketingBoards(
                launch: ids.indices.contains(0) ? ids[0] : nil,
                design: ids.indices.contains(1) ? ids[1] : nil,
                shell: ids.indices.contains(2) ? ids[2] : nil)
        }

        private func seedMarketingClips(
            store: any FullClipStore, boards: MarketingBoards, now: Date
        ) async -> [ClipItem] {
            let codeBody = """
                func loadClip(id: UUID) async throws -> ClipPayload {
                    try await store.payload(for: id)
                }
                """
            let code = ClipItem(
                createdAt: now, kind: .code, title: "Async clip loader",
                preview: codeBody, contentHash: "marketing-code",
                sourceAppBundleID: "com.apple.dt.Xcode")
            let color = ClipItem(
                createdAt: now.addingTimeInterval(-120), kind: .color, title: "Ocean Teal",
                preview: "#0B7A6F", contentHash: "marketing-color",
                sourceAppBundleID: "com.figma.Desktop")
            let linkURL =
                "https://docs.gancho.app:8443/guides/paste-stack?platform=macos&tab=shortcuts#quick-paste"
            let link = ClipItem(
                createdAt: now.addingTimeInterval(-480), kind: .url,
                title: "Paste Stack shortcuts", preview: linkURL, contentHash: "marketing-link",
                sourceAppBundleID: "com.apple.Safari")
            let jsonBody =
                #"{"app":"gancho","version":"0.12.0","arch":"arm64","encrypted":true}"#
            let json = ClipItem(
                createdAt: now.addingTimeInterval(-2_400), kind: .json,
                title: "Release webhook payload", preview: jsonBody, contentHash: "marketing-json",
                sourceAppBundleID: "com.apple.Terminal")
            let secret = ClipItem(
                createdAt: now.addingTimeInterval(-3_600), kind: .secret, preview: "●●●● 7Rq8",
                contentHash: "marketing-secret", sourceAppBundleID: "com.apple.Terminal",
                isSensitive: true, expiresAt: now.addingTimeInterval(570))
            let shellBody = "xcrun notarytool submit dist/Gancho-0.12.0.dmg --wait"
            let shell = ClipItem(
                createdAt: now.addingTimeInterval(-6_900), kind: .code,
                title: "Notarize release DMG", preview: shellBody, contentHash: "marketing-shell",
                sourceAppBundleID: "com.apple.Terminal")
            let coral = ClipItem(
                createdAt: now.addingTimeInterval(-12_600), kind: .color, title: "Sunset Coral",
                preview: "#E86A33", contentHash: "marketing-coral",
                sourceAppBundleID: "com.figma.Desktop")

            let textClips: [(ClipItem, String, UUID?)] = [
                (code, codeBody, boards.launch),
                (color, "#0B7A6F", boards.design),
                (link, linkURL, boards.launch),
                (json, jsonBody, boards.shell),
                (secret, "synthetic-demo-token-7Rq8", nil),
                (shell, shellBody, boards.shell),
                (coral, "#E86A33", boards.design)
            ]
            for (item, body, boardID) in textClips {
                _ = try? await store.insert(item, content: .text(body))
                if let boardID { try? await store.assign(clipID: item.id, toBoard: boardID) }
            }
            for starred in [code, color, link] {
                try? await store.setPinned(id: starred.id, true)
                try? await store.assign(clipID: starred.id, toBoard: Pinboard.favoritesID)
            }

            await seedMarketingImages(store: store, designBoard: boards.design, now: now)
            return [code, color, link]
        }

        private func seedMarketingImages(
            store: any FullClipStore, designBoard: UUID?, now: Date
        ) async {
            if let posterData = Self.marketingPosterPNG() {
                let poster = ClipItem(
                    createdAt: now.addingTimeInterval(-960), kind: .image,
                    title: "Launch hero card", contentHash: "marketing-poster",
                    sourceAppBundleID: "com.figma.Desktop")
                _ = try? await store.insert(
                    poster, content: .binary(data: posterData, typeIdentifier: "public.png"))
                if let designBoard {
                    try? await store.assign(clipID: poster.id, toBoard: designBoard)
                }
            }
            if let ocrData = Self.marketingOCRReceiptPNG() {
                let receipt = ClipItem(
                    createdAt: now.addingTimeInterval(-1_680), kind: .image,
                    title: "Release receipt · v0.12", contentHash: "marketing-ocr-receipt",
                    sourceAppBundleID: "com.apple.Preview")
                _ = try? await store.insert(
                    receipt, content: .binary(data: ocrData, typeIdentifier: "public.png"))
            }
        }

        private func seedMarketingSnippets(store: any FullClipStore, now: Date) async {
            let specs: [(String, String, String)] = [
                (
                    "Bug report", "bug",
                    "Steps to reproduce:\n1. {step}\nExpected: {expected}\nActual: {actual}"
                ),
                (
                    "PR review checklist", "pr",
                    "Verified build, strict lint, tests, and {scope} on Apple Silicon."
                ),
                (
                    "Standup update", "standup",
                    "Yesterday: {done}\nToday: {next}\nBlockers: none"
                )
            ]
            for (index, (title, keyword, body)) in specs.enumerated() {
                let created = now.addingTimeInterval(-14_400 - Double(index) * 1_800)
                let item = ClipItem(
                    createdAt: created, title: title, preview: body,
                    contentHash: ClipItem.hash(of: body, kind: .text))
                guard (try? await store.insert(item, content: .text(body))) != nil else {
                    continue
                }
                try? await store.promoteToSnippet(id: item.id, title: title)
                try? await store.setKeyword(id: item.id, keyword: keyword)
            }
        }

        private func seedMarketingSavedFilters() async {
            _ = await savedFilters.save(
                SmartCollectionRule(name: "Code & JSON", kinds: [.code, .json]))
            _ = await savedFilters.save(
                SmartCollectionRule(name: "Design assets", kinds: [.color, .image]))
        }

        private func seedMarketingPrivacyReceipt(store: any FullClipStore, now: Date) async {
            try? await store.recordPrivateCapture(
                sourceAppBundleID: "com.apple.dt.Xcode", count: 38, at: now)
            try? await store.recordPrivateCapture(
                sourceAppBundleID: "com.apple.Safari", count: 24, at: now)
            try? await store.recordPrivateReuse(
                targetAppBundleID: "com.apple.dt.Xcode", itemCount: 19, at: now)
            try? await store.recordPrivateSkippedCapture(isProtected: true, count: 14, at: now)
            try? await store.recordPrivateSensitiveExpiry(count: 3, at: now)
        }

        /// Editorial emerald-and-amber layered graphic for ambient tint and gallery cards.
        private static func marketingPosterPNG() -> Data? {
            let size = NSSize(width: 640, height: 360)
            guard let bitmap = makeBitmap(size: size, scale: 2),
                let context = NSGraphicsContext(bitmapImageRep: bitmap)
            else { return nil }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context

            let bg = NSGradient(
                colors: [
                    NSColor(calibratedRed: 0.04, green: 0.24, blue: 0.22, alpha: 1),
                    NSColor(calibratedRed: 0.06, green: 0.42, blue: 0.34, alpha: 1),
                    NSColor(calibratedRed: 0.14, green: 0.56, blue: 0.42, alpha: 1)
                ])
            bg?.draw(in: NSRect(origin: .zero, size: size), angle: 35)

            let glow = NSGradient(
                starting: NSColor(calibratedRed: 0.96, green: 0.52, blue: 0.24, alpha: 0.92),
                ending: NSColor(calibratedRed: 0.96, green: 0.52, blue: 0.24, alpha: 0))
            glow?.draw(
                in: NSBezierPath(ovalIn: NSRect(x: 330, y: 120, width: 290, height: 290)),
                relativeCenterPosition: .zero)

            let cardRect = NSRect(x: 44, y: 42, width: 320, height: 224)
            NSColor(calibratedWhite: 1, alpha: 0.14).setFill()
            NSBezierPath(roundedRect: cardRect, xRadius: 20, yRadius: 20).fill()
            NSColor(calibratedWhite: 1, alpha: 0.28).setStroke()
            let stroke = NSBezierPath(
                roundedRect: cardRect.insetBy(dx: 0.5, dy: 0.5), xRadius: 20, yRadius: 20)
            stroke.lineWidth = 1
            stroke.stroke()

            let pillRect = NSRect(x: 68, y: 214, width: 112, height: 26)
            NSColor(calibratedRed: 0.20, green: 0.82, blue: 0.46, alpha: 0.95).setFill()
            NSBezierPath(roundedRect: pillRect, xRadius: 13, yRadius: 13).fill()

            drawPosterText(in: cardRect)
            NSGraphicsContext.restoreGraphicsState()
            return bitmap.representation(using: .png, properties: [:])
        }

        private static func drawPosterText(in cardRect: NSRect) {
            let badgeAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12, weight: .bold),
                .foregroundColor: NSColor(calibratedRed: 0.03, green: 0.11, blue: 0.05, alpha: 1)
            ]
            ("RELEASE 0.12" as NSString).draw(
                at: NSPoint(x: 83, y: 219), withAttributes: badgeAttrs)

            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 28, weight: .bold),
                .foregroundColor: NSColor.white
            ]
            ("Gancho Studio" as NSString).draw(
                at: NSPoint(x: cardRect.minX + 24, y: cardRect.minY + 116),
                withAttributes: titleAttrs)

            let subAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 14, weight: .medium),
                .foregroundColor: NSColor(calibratedWhite: 1, alpha: 0.82)
            ]
            ("Encrypted · Local-first · Apple Silicon" as NSString).draw(
                at: NSPoint(x: cardRect.minX + 24, y: cardRect.minY + 86),
                withAttributes: subAttrs)

            let barColors: [NSColor] = [
                NSColor(calibratedRed: 0.20, green: 0.82, blue: 0.46, alpha: 1),
                NSColor(calibratedRed: 0.96, green: 0.52, blue: 0.24, alpha: 1),
                NSColor(calibratedRed: 0.16, green: 0.68, blue: 0.72, alpha: 1)
            ]
            for (index, color) in barColors.enumerated() {
                color.setFill()
                let rect = NSRect(
                    x: cardRect.minX + 24 + CGFloat(index) * 34, y: cardRect.minY + 28, width: 24,
                    height: 24)
                NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7).fill()
            }
        }

        private struct OCRLine {
            let text: String
            let yOffset: CGFloat
            let font: NSFont
            let color: NSColor
        }

        /// Crisp synthetic release-receipt card with clean typography for Vision OCR.
        private static func marketingOCRReceiptPNG() -> Data? {
            let size = NSSize(width: 720, height: 340)
            guard let bitmap = makeBitmap(size: size, scale: 1),
                let context = NSGraphicsContext(bitmapImageRep: bitmap)
            else { return nil }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context

            NSColor(calibratedRed: 0.97, green: 0.98, blue: 0.98, alpha: 1).setFill()
            NSRect(origin: .zero, size: size).fill()

            let frame = NSRect(x: 24, y: 24, width: size.width - 48, height: size.height - 48)
            NSColor.white.setFill()
            NSBezierPath(roundedRect: frame, xRadius: 18, yRadius: 18).fill()
            NSColor(calibratedWhite: 0.86, alpha: 1).setStroke()
            let border = NSBezierPath(roundedRect: frame, xRadius: 18, yRadius: 18)
            border.lineWidth = 1.5
            border.stroke()

            let lines: [OCRLine] = [
                OCRLine(
                    text: "Gancho v0.12.0 Release", yOffset: 232,
                    font: .systemFont(ofSize: 32, weight: .bold), color: .black),
                OCRLine(
                    text: "Signed and notarized for macOS", yOffset: 174,
                    font: .systemFont(ofSize: 26, weight: .medium),
                    color: NSColor(calibratedWhite: 0.18, alpha: 1)),
                OCRLine(
                    text: "https://gancho.app/docs", yOffset: 114,
                    font: .monospacedSystemFont(ofSize: 24, weight: .semibold),
                    color: NSColor(calibratedRed: 0.06, green: 0.44, blue: 0.24, alpha: 1)),
                OCRLine(
                    text: "SHA-256 verified · zero telemetry", yOffset: 56,
                    font: .systemFont(ofSize: 22, weight: .regular),
                    color: NSColor(calibratedWhite: 0.28, alpha: 1))
            ]
            for line in lines {
                (line.text as NSString).draw(
                    at: NSPoint(x: 56, y: line.yOffset),
                    withAttributes: [.font: line.font, .foregroundColor: line.color])
            }
            NSGraphicsContext.restoreGraphicsState()
            return bitmap.representation(using: .png, properties: [:])
        }

        private static func makeBitmap(size: NSSize, scale: Int) -> NSBitmapImageRep? {
            guard
                let bitmap = NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale,
                    pixelsHigh: Int(size.height) * scale, bitsPerSample: 8,
                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
            else { return nil }
            bitmap.size = size
            return bitmap
        }
    #endif
}
