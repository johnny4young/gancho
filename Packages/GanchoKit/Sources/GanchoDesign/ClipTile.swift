import GanchoKit
import SwiftUI

/// A clip's leading tile. Neutral with a line glyph, except where the content
/// is the picture: a colour is its swatch, an image its thumbnail, a protected
/// clip with a lifetime is the ring that counts it down, and standard-density
/// URL rows can opt into a local 1-letter domain monogram. Rows, cards and the
/// menu-bar menu share it.
public struct ClipTile: View {
    let item: ClipItem
    let size: CGFloat
    /// The caller hides every preview (Private Mode, screen sharing).
    let hidden: Bool
    let thumbnail: Image?
    let countdown: Countdown?
    /// A compact list row's 16 pt tile, whose glyph fills more of it.
    let dense: Bool
    /// Opt-in local domain marker for standard list rows; secondary surfaces
    /// (menu bar, CopyHUD, drag previews, extensions) keep neutral glyphs.
    let showsDomainBadge: Bool

    /// Minimum tile dimension (pt) allowed to draw a text monogram so glyphs
    /// stay readable and respect the 11 pt floor.
    nonisolated public static let minimumMonogramTileSize: CGFloat = 24

    public init(
        item: ClipItem, size: CGFloat, previewsHidden: Bool, thumbnail: Image? = nil,
        sensitiveLifetime: TimeInterval? = nil, dense: Bool = false,
        showsDomainBadge: Bool = false
    ) {
        self.item = item
        self.size = size
        self.hidden = previewsHidden
        self.thumbnail = thumbnail
        self.countdown = Countdown(item: item, lifetime: sensitiveLifetime)
        self.dense = dense
        self.showsDomainBadge = showsDomainBadge
    }

    private static let cornerRatio: CGFloat = ClipCard.isTouchRow ? 11 / 40 : 8 / 34

    /// The glyph a kind shows on the neutral tile: outlines only.
    nonisolated public static func symbolName(for kind: ClipContentKind) -> String {
        switch kind {
        case .secret: "lock"
        case .email: "at"
        default: kind.symbolName
        }
    }

    /// Monogram point size, floored at `PanelTextStyle.minimumBaseSize` (11 pt).
    nonisolated public static func monogramFontSize(for tileSize: CGFloat) -> CGFloat {
        max(PanelTextStyle.minimumBaseSize, (tileSize * 0.44).rounded())
    }

    /// Local URL badge when opted in: renders a 1-letter monogram only on
    /// unmasked non-dense tiles at least 24 pt wide, falling back to an outline
    /// SF Symbol otherwise.
    nonisolated public static func resolvedURLBadge(
        item: ClipItem, size: CGFloat, masked: Bool, dense: Bool, showsDomainBadge: Bool
    ) -> LinkDomainBadge? {
        guard showsDomainBadge, item.kind == .url else { return nil }
        let badge = LinkDomainBadge.resolve(preview: item.preview, masked: masked)
        if case .monogram = badge, dense || size < minimumMonogramTileSize {
            return .symbol("link")
        }
        return badge
    }

    public var body: some View {
        let masked = hidden || ClipSafePresentation.requiresMasking(item)
        let shape = RoundedRectangle(cornerRadius: size * Self.cornerRatio, style: .continuous)
        Group {
            if item.kind == .image, !masked, let thumbnail {
                thumbnail
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(shape)
                    .overlay(
                        shape.strokeBorder(.separator, lineWidth: GanchoTokens.Stroke.hairline))
            } else if item.kind == .color, !masked, let value = ColorValue.parse(item.preview) {
                shape.fill(Color(Color.Resolved(value)))
                    .overlay(
                        shape.strokeBorder(.separator, lineWidth: GanchoTokens.Stroke.hairline))
            } else if !hidden, let countdown {
                TimeRing(countdown, lineWidth: max(1.5, size / 17)) {
                    glyph("lock", scale: glyphScale(lock: true))
                }
            } else if let badge = Self.resolvedURLBadge(
                item: item, size: size, masked: masked, dense: dense,
                showsDomainBadge: showsDomainBadge)
            {
                domainBadgeView(badge, shape: shape)
            } else {
                shape.fill(GanchoTokens.Palette.controlFill)
                    .overlay {
                        glyph(Self.symbolName(for: item.kind), scale: glyphScale(lock: false))
                    }
            }
        }
        .frame(width: size, height: size)
    }

    @ViewBuilder
    private func domainBadgeView(_ badge: LinkDomainBadge, shape: RoundedRectangle) -> some View {
        switch badge {
        case .monogram(let letter):
            shape.fill(GanchoTokens.Palette.controlFill)
                .overlay(
                    shape.strokeBorder(
                        GanchoTokens.Palette.hairline, lineWidth: GanchoTokens.Stroke.hairline)
                )
                .overlay {
                    Text(verbatim: letter)
                        .font(
                            .system(
                                size: Self.monogramFontSize(for: size),
                                weight: .semibold,
                                design: .rounded)
                        )
                        .foregroundStyle(GanchoTokens.Palette.ink2)
                        .accessibilityHidden(true)
                }
        case .symbol(let name):
            shape.fill(GanchoTokens.Palette.controlFill)
                .overlay {
                    glyph(name, scale: glyphScale(lock: false))
                }
        }
    }

    private func glyph(_ name: String, scale: CGFloat) -> some View {
        Image(systemName: name)
            .font(.system(size: size * scale, weight: .regular))
            .foregroundStyle(GanchoTokens.Palette.ink2)
    }

    func glyphScale(lock: Bool) -> CGFloat {
        switch (dense, lock) {
        case (false, false): 0.41
        case (false, true): 0.34
        case (true, false): 0.58
        case (true, true): 0.5
        }
    }
}
