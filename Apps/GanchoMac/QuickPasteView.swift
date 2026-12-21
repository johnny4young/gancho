import AppKit
import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

/// Compact 1-column cursor-anchored mini-list for immediate keyboard or click paste
/// of up to 9 recent clips.
struct QuickPasteView: View {
    @Environment(AppModel.self) private var model
    let session: QuickPasteSession
    let onContentSizeChange: (CGSize) -> Void
    @Namespace private var selectionNamespace
    @AppStorage private var panelTextSizeRaw: String
    @AppStorage private var panelContentFontRaw: String
    @AppStorage private var translucentBackground: Bool

    init(
        session: QuickPasteSession,
        displayDefaults: UserDefaults = .standard,
        onContentSizeChange: @escaping (CGSize) -> Void = { _ in }
    ) {
        self.session = session
        self.onContentSizeChange = onContentSizeChange
        _panelTextSizeRaw = AppStorage(
            wrappedValue: PanelTextSize.standard.rawValue,
            PanelTextSize.storageKey,
            store: displayDefaults)
        _panelContentFontRaw = AppStorage(
            wrappedValue: PanelContentFont.geist.rawValue,
            PanelContentFont.storageKey,
            store: displayDefaults)
        _translucentBackground = AppStorage(
            wrappedValue: false,
            PanelTranslucency.storageKey,
            store: displayDefaults)
    }

    private var typeScale: CGFloat {
        PanelTextSize.resolved(panelTextSizeRaw).scale
    }

    private var contentFont: PanelContentFont {
        PanelContentFont.resolved(panelContentFontRaw)
    }

    private var usesOpaqueSurface: Bool {
        #if DEBUG
            if CommandLine.arguments.contains("-opaque-panel-for-ui-test") { return true }
        #endif
        return !PanelTranslucency.isEffective(enabled: translucentBackground)
    }

    var body: some View {
        Group {
            if session.items.isEmpty {
                emptyState
            } else {
                listContent
            }
        }
        .frame(width: 320 * typeScale)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGSize.self) {
            $0.size
        } action: { size in
            onContentSizeChange(size)
        }
        .clipShape(RoundedRectangle(cornerRadius: GanchoTokens.Radius.lg, style: .continuous))
        .ganchoSurface(radius: GanchoTokens.Radius.lg, level: .panel)
        .environment(\.ganchoOpaqueSurfaces, usesOpaqueSurface)
        .environment(\.panelTypeScale, typeScale)
        .environment(\.panelContentFont, contentFont)
        .ignoresSafeArea()
        .background {
            #if DEBUG
                if CommandLine.arguments.contains("-opaque-panel-for-ui-test") {
                    GanchoTokens.Palette.surface(.panel)
                }
            #endif
        }
        .onChange(of: model.pendingDeletionIDs) { _, pendingIDs in
            session.reconcilePendingDeletions(pendingIDs)
        }
    }

    private var emptyState: some View {
        Text("Nothing copied yet")
            .panelFont(.callout)
            .foregroundStyle(GanchoTokens.Palette.ink3)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, GanchoTokens.Spacing.md)
            .padding(.horizontal, GanchoTokens.Spacing.sm)
            .accessibilityIdentifier("quick-paste-empty")
    }

    private var listContent: some View {
        VStack(spacing: GanchoTokens.Spacing.xxs) {
            ForEach(Array(session.items.enumerated()), id: \.element.id) { index, item in
                row(for: item, index: index)
            }
        }
        .padding(GanchoTokens.Spacing.xs)
    }

    private func row(for item: ClipItem, index: Int) -> some View {
        let isSelected = session.selectedIndex == index
        return ClipCard(
            item: item,
            isSelected: isSelected,
            previewsHidden: model.previewsHidden,
            shortcutNumber: index + 1,
            thumbnail: model.thumbnails.cached(for: item),
            selectionNamespace: selectionNamespace,
            isSelectionAnchor: isSelected,
            sensitiveLifetime: model.retentionPolicy.sensitiveLifetime,
            density: .compact,
            shortcutBadgeStyle: .plainNumber,
            displayTimestamp: session.orderByLastUsed ? item.lastPastedOrCapturedAt : nil,
            showsDomainBadge: true
        )
        .task(id: ClipContentVersion(item)) {
            await model.thumbnails.ensureLoaded(item)
        }
        .onTapGesture {
            let asPlainText = NSEvent.modifierFlags.contains(.option)
            session.selectedIndex = index
            session.paste(item, asPlainText: asPlainText, using: model)
        }
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            session.selectedIndex = index
            session.paste(item, asPlainText: false, using: model)
        }
    }
}
