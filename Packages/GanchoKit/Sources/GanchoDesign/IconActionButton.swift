import SwiftUI

/// Compact icon actions keep one label for help and accessibility, with a
/// hit area that scales alongside the panel's text instead of the glyph alone.
public struct IconActionButton: View {
    let title: LocalizedStringKey
    let help: LocalizedStringKey?
    let systemImage: String
    let identifier: String
    let role: ButtonRole?
    let action: () -> Void
    @Environment(\.panelTypeScale) private var typeScale
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    public init(
        _ title: LocalizedStringKey, systemImage: String, identifier: String,
        help: LocalizedStringKey? = nil, role: ButtonRole? = nil, action: @escaping () -> Void
    ) {
        self.title = title
        self.help = help
        self.systemImage = systemImage
        self.identifier = identifier
        self.role = role
        self.action = action
    }

    public var body: some View {
        Button(role: role, action: action) {
            Image(systemName: systemImage)
                .panelFont(.callout)
                .frame(minWidth: targetSize, minHeight: targetSize)
                .background(
                    GanchoTokens.Palette.controlFill.opacity(isHovered && isEnabled ? 1 : 0),
                    in: RoundedRectangle(cornerRadius: GanchoTokens.Radius.sm, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        #if os(macOS)
            .onHover { isHovered = $0 }
            .animation(GanchoMotion.quick(reduceMotion: reduceMotion), value: isHovered)
        #endif
        .help(help ?? title)
        .accessibilityLabel(Text(title))
        .accessibilityIdentifier(identifier)
    }

    private var targetSize: CGFloat {
        #if os(macOS)
            GanchoTokens.HitTarget.control * typeScale
        #else
            GanchoTokens.HitTarget.touch
        #endif
    }
}
