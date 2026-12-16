import AppKit
import ClipboardCore
import GanchoDesign
import GanchoKit
import SwiftUI
import UniformTypeIdentifiers

/// "Clipboard Wrapped": a shareable stats card — counters and kinds only,
/// generated and rendered 100% locally. The share artifact is a PNG the
/// user explicitly saves; nothing is posted anywhere by Gancho.
struct WrappedView: View {
    let stats: WrappedStats

    var body: some View {
        VStack(spacing: GanchoTokens.Spacing.md) {
            Image("GanchoMarkBare")
                .resizable()
                .frame(width: 36, height: 36)
                .foregroundStyle(GanchoTokens.Palette.brandGreen)
                .accessibilityHidden(true)
            Text("My Clipboard, Wrapped")
                .font(.title.bold())
            Text(verbatim: "\(stats.totalCaptured)")
                .font(.system(size: 64, weight: .heavy, design: .rounded))
            Group {
                if stats.totalCaptured == 1 {
                    Text("clip captured")
                } else {
                    Text("clips captured")
                }
            }
            .foregroundStyle(.secondary)

            HStack(spacing: GanchoTokens.Spacing.lg) {
                statColumn(
                    value: Text(verbatim: "\(stats.pastedBack)"), labelKey: "pasted back")
                statColumn(
                    value: stats.topKind.map { Text(LocalizedStringKey($0.rawValue)) }
                        ?? Text(verbatim: "—"),
                    labelKey: "favorite type")
                statColumn(
                    value: Text(verbatim: "\(stats.secretsProtected)"),
                    labelKey: stats.secretsProtected == 1
                        ? LocalizedStringKey("secret protected")
                        : LocalizedStringKey("secrets protected"))
            }
            Text(verbatim: "gancho.app")
                .font(.footnote)
                .foregroundStyle(.tertiary)
        }
        .padding(GanchoTokens.Spacing.xl)
        .frame(width: 420, height: 420)
        .background(.background)
        .accessibilityIdentifier("wrapped-card")
    }

    private func statColumn(value: Text, labelKey: LocalizedStringKey) -> some View {
        VStack {
            value.font(.title2.bold())
            Text(labelKey).font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Counters only — the artifact cannot leak content by construction.
struct WrappedStats: Sendable, Equatable {
    var totalCaptured: Int
    var pastedBack: Int
    var topKind: ClipContentKind?
    var secretsProtected: Int

    @MainActor
    static func gather(model: AppModel) async -> WrappedStats {
        let total = (try? await model.store.count()) ?? 0
        let recents = (try? await model.store.items(offset: 0, limit: 200)) ?? []
        let topKind = Dictionary(grouping: recents, by: \.kind)
            .max { $0.value.count < $1.value.count }?.key
        let counts = model.privacyEvents.countsByReason(
            since: Date(timeIntervalSinceNow: -365 * 86_400))
        let inMemorySecrets = CaptureIgnoreReason.secretsProtected(in: counts)
        let pastebackCount =
            model.defaults.object(forKey: "first-pasteback-at") != nil
            ? max(1, model.defaults.integer(forKey: "pasteback-count")) : 0
        let receipt: PrivateActivityReceipt? =
            model.fullStore != nil ? await model.privateActivityReceipt() : nil
        return WrappedStats(
            totalCaptured: max(total, receipt?.captures ?? 0),
            pastedBack: max(pastebackCount, receipt?.reusedItems ?? 0),
            topKind: topKind,
            secretsProtected: max(receipt?.protectedCaptures ?? 0, inMemorySecrets))
    }
}

@MainActor
enum WrappedExporter {
    /// Renders the card to a PNG at 2x for sharing.
    static func savePNG(stats: WrappedStats) {
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let renderer = ImageRenderer(
            content: WrappedView(stats: stats)
                .ganchoTinted()
                .environment(\.colorScheme, isDark ? .dark : .light))
        renderer.scale = 2
        guard let image = renderer.cgImage else { return }
        #if DEBUG
            if let index = CommandLine.arguments.firstIndex(of: "-ui-test-wrapped-output"),
                CommandLine.arguments.indices.contains(index + 1)
            {
                let url = URL(fileURLWithPath: CommandLine.arguments[index + 1])
                write(image, to: url)
                return
            }
        #endif
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "gancho-wrapped.png"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        write(image, to: url)
    }

    private static func write(_ image: CGImage, to url: URL) {
        guard
            let destination = CGImageDestinationCreateWithURL(
                url as CFURL, "public.png" as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
    }
}
