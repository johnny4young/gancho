import SwiftUI

/// Renders Markdown clips containing GFM pipe tables as interleaved prose runs
/// and structured tables, preserving plain text when no table is present.
public struct MarkdownPreviewView: View {
    let text: String
    let textStyle: PanelTextStyle
    let cellStyle: PanelTextStyle

    @Environment(\.panelTypeScale) private var typeScale
    @State private var availableWidth: CGFloat = 0
    @State private var blocksMemo = ViewMemo<String, [MarkdownPreviewBlock]>()

    public init(
        text: String,
        textStyle: PanelTextStyle = .body,
        cellStyle: PanelTextStyle = .callout
    ) {
        self.text = text
        self.textStyle = textStyle
        self.cellStyle = cellStyle
    }

    /// Ignores width changes no wider than a legacy scroller, so a vertical
    /// scroller appearing cannot re-flow the columns and toggle itself back.
    static func adoptedWidth(current: CGFloat, measured: CGFloat) -> CGFloat {
        abs(measured - current) <= 20 ? current : measured
    }

    public var body: some View {
        let blocks = blocksMemo.value(for: text, compute: MarkdownTableParser.blocks(in:))
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs * typeScale) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .text(let prose):
                    Text(verbatim: prose)
                        .panelContentFont(textStyle)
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
            availableWidth = Self.adoptedWidth(current: availableWidth, measured: width)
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
    @State private var cellsMemo = ViewMemo<CellsKey, [[AttributedString]]>()

    struct CellsKey: Equatable {
        let table: MarkdownTable
        let style: PanelTextStyle
        let scale: CGFloat
    }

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

    /// Header row first, then body rows padded to the column count. Inline
    /// Markdown parsing is the costly part, so it runs once per table and scale.
    private var renderedCells: [[AttributedString]] {
        let key = CellsKey(table: table, style: textStyle, scale: typeScale)
        return cellsMemo.value(for: key) { key in
            let columns = key.table.alignments.indices
            let render = { (value: String, isHeader: Bool) in
                MarkdownTableParser.inlineAttributedString(
                    value, style: key.style, scale: key.scale, isHeader: isHeader)
            }
            return [key.table.headers.map { render($0, true) }]
                + key.table.rows.map { row in
                    columns.map { render(row.indices.contains($0) ? row[$0] : "", false) }
                }
        }
    }

    var tableGrid: some View {
        let shape = RoundedRectangle(cornerRadius: GanchoTokens.Radius.md, style: .continuous)
        let cells = renderedCells
        return Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
            headerRow(cells[0])
            if cells.count > 1 {
                horizontalDivider
                ForEach(1..<cells.count, id: \.self) { rowIndex in
                    if rowIndex > 1 { horizontalDivider }
                    bodyRow(cells[rowIndex], index: rowIndex - 1)
                }
            }
        }
        // Row-filling cells must not stretch the grid inside a bounded container.
        .fixedSize(horizontal: false, vertical: true)
        .background(tableBackground)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(borderColor, lineWidth: GanchoTokens.Stroke.hairline)
                .allowsHitTesting(false)
        }
    }

    private func headerRow(_ headers: [AttributedString]) -> some View {
        GridRow {
            ForEach(Array(headers.enumerated()), id: \.offset) { columnIndex, header in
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

    private func bodyRow(_ row: [AttributedString], index: Int) -> some View {
        GridRow {
            ForEach(Array(table.alignments.enumerated()), id: \.offset) {
                columnIndex, columnAlign in
                if columnIndex > 0 { verticalDivider }
                cell(row[columnIndex], alignment: columnAlign, isHeader: false)
            }
        }
        .background(index.isMultiple(of: 2) ? Color.clear : stripeBackground)
    }

    private func cell(
        _ attributed: AttributedString,
        alignment: MarkdownTableAlignment,
        isHeader: Bool
    ) -> some View {
        Text(attributed)
            .foregroundStyle(GanchoTokens.Palette.ink)
            .multilineTextAlignment(textAlignment(for: alignment))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, GanchoTokens.Spacing.xs * typeScale)
            .padding(.vertical, (GanchoTokens.Spacing.xxs + 2) * typeScale)
            // Fill the row height: GridRow backgrounds paint per cell, not per row.
            .frame(
                maxWidth: maxColumnWidth, maxHeight: .infinity,
                alignment: frameAlignment(for: alignment)
            )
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

/// Recomputes a derived value only when its key changes. Held in `@State`, it
/// survives view re-creation without invalidating the view when it updates.
@MainActor
final class ViewMemo<Key: Equatable, Value> {
    private var entry: (key: Key, value: Value)?

    func value(for key: Key, compute: (Key) -> Value) -> Value {
        if let entry, entry.key == key { return entry.value }
        let value = compute(key)
        entry = (key, value)
        return value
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
