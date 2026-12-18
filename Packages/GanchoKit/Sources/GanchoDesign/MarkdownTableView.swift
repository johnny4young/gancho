import SwiftUI

/// Renders Markdown clips containing GFM pipe tables as interleaved prose runs
/// and structured tables, preserving plain text when no table is present.
public struct MarkdownPreviewView: View {
    let text: String
    let textStyle: PanelTextStyle
    let cellStyle: PanelTextStyle
    private let blocks: [MarkdownPreviewBlock]

    @Environment(\.panelTypeScale) private var typeScale
    @State private var availableWidth: CGFloat = 0

    public init(
        text: String,
        textStyle: PanelTextStyle = .body,
        cellStyle: PanelTextStyle = .callout
    ) {
        self.text = text
        self.textStyle = textStyle
        self.cellStyle = cellStyle
        self.blocks = MarkdownTableParser.blocks(in: text)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs * typeScale) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .text(let prose):
                    Text(verbatim: prose)
                        .panelFont(textStyle)
                        .foregroundStyle(GanchoTokens.Palette.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .table(let table):
                    MarkdownTableView(
                        table: table,
                        textStyle: cellStyle,
                        availableWidth: availableWidth)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) {
            $0.size.width.rounded()
        } action: { width in
            availableWidth = width
        }
        // Preserve nested table and button accessibility identifiers when the caller sets one.
        .accessibilityElement(children: .contain)
        .textSelection(.enabled)
    }
}

/// Renders one parsed GFM table with aligned columns, horizontal overflow
/// scrolling, and contrast/surface adaptation for Light, Dark, and solid modes.
public struct MarkdownTableView: View {
    public struct Appearance: Equatable, Sendable {
        public let usesSolidSurface: Bool
        public let usesStrongHairline: Bool

        public init(
            opaqueSurfaces: Bool,
            reduceTransparency: Bool,
            increasedContrast: Bool
        ) {
            self.usesStrongHairline = increasedContrast
            self.usesSolidSurface = opaqueSurfaces || reduceTransparency || increasedContrast
        }
    }

    let table: MarkdownTable
    let textStyle: PanelTextStyle
    let availableWidth: CGFloat

    @Environment(\.panelTypeScale) private var typeScale
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.ganchoOpaqueSurfaces) private var opaqueSurfaces

    public init(
        table: MarkdownTable,
        textStyle: PanelTextStyle = .callout,
        availableWidth: CGFloat = 0
    ) {
        self.table = table
        self.textStyle = textStyle
        self.availableWidth = availableWidth
    }

    private var appearance: Appearance {
        Appearance(
            opaqueSurfaces: opaqueSurfaces,
            reduceTransparency: reduceTransparency,
            increasedContrast: contrast == .increased)
    }

    private var borderColor: Color {
        appearance.usesStrongHairline
            ? GanchoTokens.Palette.hairline2 : GanchoTokens.Palette.hairline
    }
    private var tableBackground: Color {
        appearance.usesSolidSurface
            ? GanchoTokens.Palette.surface(.panel) : GanchoTokens.Palette.surface(.card)
    }
    private var headerBackground: Color {
        appearance.usesSolidSurface
            ? GanchoTokens.Palette.surface(.control) : GanchoTokens.Palette.controlFill
    }
    private var stripeBackground: Color {
        appearance.usesSolidSurface
            ? GanchoTokens.Palette.surface(.card)
            : GanchoTokens.Palette.controlFill.opacity(0.45)
    }

    /// Caps wide text columns so prose cells wrap cleanly while multi-column
    /// tables scroll horizontally without expanding the surrounding panel.
    private var maxColumnWidth: CGFloat {
        let count = max(1, table.alignments.count)
        let scaledFloor = 150 * typeScale
        let scaledCap = 280 * typeScale
        guard availableWidth > 0 else { return scaledCap }
        if count == 1 { return max(scaledFloor, availableWidth - GanchoTokens.Spacing.md) }
        return min(max(scaledFloor, availableWidth * 0.6), scaledCap)
    }

    public var body: some View {
        ScrollView(.horizontal) {
            tableGrid
        }
        .scrollIndicators(.automatic)
        .id(table)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("markdown-table")
    }

    var tableGrid: some View {
        let shape = RoundedRectangle(cornerRadius: GanchoTokens.Radius.md, style: .continuous)
        return Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
            headerRow
            if !table.rows.isEmpty {
                horizontalDivider
                ForEach(Array(table.rows.enumerated()), id: \.offset) { rowIndex, row in
                    if rowIndex > 0 { horizontalDivider }
                    bodyRow(row, index: rowIndex)
                }
            }
        }
        .background(tableBackground)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(borderColor, lineWidth: GanchoTokens.Stroke.hairline)
                .allowsHitTesting(false)
        }
    }

    private var headerRow: some View {
        GridRow {
            ForEach(Array(table.headers.enumerated()), id: \.offset) { columnIndex, header in
                if columnIndex > 0 { verticalDivider }
                cell(
                    header,
                    alignment: alignment(at: columnIndex),
                    isHeader: true
                )
                .gridColumnAlignment(horizontalAlignment(for: alignment(at: columnIndex)))
            }
        }
        .background(headerBackground)
    }

    private func bodyRow(_ row: [String], index: Int) -> some View {
        GridRow {
            ForEach(Array(table.alignments.enumerated()), id: \.offset) {
                columnIndex, columnAlign in
                if columnIndex > 0 { verticalDivider }
                let value = row.indices.contains(columnIndex) ? row[columnIndex] : ""
                cell(value, alignment: columnAlign, isHeader: false)
            }
        }
        .background(index.isMultiple(of: 2) ? Color.clear : stripeBackground)
    }

    private func cell(
        _ value: String,
        alignment: MarkdownTableAlignment,
        isHeader: Bool
    ) -> some View {
        let attributed = MarkdownTableParser.inlineAttributedString(
            value, style: textStyle, scale: typeScale, isHeader: isHeader)
        return Text(attributed)
            .foregroundStyle(GanchoTokens.Palette.ink)
            .multilineTextAlignment(textAlignment(for: alignment))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, GanchoTokens.Spacing.xs * typeScale)
            .padding(.vertical, (GanchoTokens.Spacing.xxs + 2) * typeScale)
            .frame(maxWidth: maxColumnWidth, alignment: frameAlignment(for: alignment))
            .accessibilityAddTraits(isHeader ? .isHeader : [])
    }

    private var horizontalDivider: some View {
        Rectangle()
            .fill(borderColor)
            .frame(height: GanchoTokens.Stroke.hairline)
            .gridCellUnsizedAxes(.horizontal)
    }

    private var verticalDivider: some View {
        Rectangle()
            .fill(borderColor)
            .frame(width: GanchoTokens.Stroke.hairline)
            .gridCellUnsizedAxes(.vertical)
    }

    private func alignment(at index: Int) -> MarkdownTableAlignment {
        table.alignments.indices.contains(index) ? table.alignments[index] : .unspecified
    }

    private func horizontalAlignment(for alignment: MarkdownTableAlignment) -> HorizontalAlignment {
        switch alignment {
        case .unspecified, .left: .leading
        case .center: .center
        case .right: .trailing
        }
    }

    private func frameAlignment(for alignment: MarkdownTableAlignment) -> Alignment {
        switch alignment {
        case .unspecified, .left: .leading
        case .center: .center
        case .right: .trailing
        }
    }

    private func textAlignment(for alignment: MarkdownTableAlignment) -> TextAlignment {
        switch alignment {
        case .unspecified, .left: .leading
        case .center: .center
        case .right: .trailing
        }
    }
}

/// Switches a clip preview between formatted GFM tables and raw Markdown text.
public struct MarkdownPreviewToggleButton: View {
    @Binding var showsRaw: Bool
    let identifier: String

    public init(showsRaw: Binding<Bool>, identifier: String) {
        _showsRaw = showsRaw
        self.identifier = identifier
    }

    public var body: some View {
        let titleKey: LocalizedStringKey = showsRaw ? "Preview" : "Raw"
        let accessibilityKey: LocalizedStringKey =
            showsRaw ? "Show formatted table" : "Show raw Markdown"
        Button {
            showsRaw.toggle()
        } label: {
            Label(titleKey, systemImage: showsRaw ? "tablecells" : "doc.plaintext")
        }
        .ganchoTextButton()
        .accessibilityHint(Text(accessibilityKey))
        .accessibilityIdentifier(identifier)
    }
}
