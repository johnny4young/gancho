import AppKit
import GanchoAppCore
import GanchoDesign
import SwiftUI

/// The action panel behind the dock's Actions button and ⌘K: one filter over
/// the clip's verbs, its transforms, recipes and on-device Smart paste,
/// floating over the peek. ↑↓ pick, ⏎ runs, esc closes.
struct PeekActionPanel: View {
    let groups: [TransformGroup]
    let title: (TransformRow) -> String
    let groupTitle: (TransformGroup) -> Text
    var groupCount: (TransformGroup) -> Int? = { _ in nil }
    let symbol: (TransformRow) -> String
    /// The key that runs the row outside this panel, when it has one.
    let key: (TransformRow) -> String?
    /// What the footer names beside "Runs on your Mac"; empty for verbs only.
    let footnote: String
    /// False for a row that has to wait, such as a new transform while one runs.
    let isEnabled: (TransformRow) -> Bool
    /// False once this panel is closing or another opening replaced it.
    let isOpen: () -> Bool
    /// Whether the filter got the keyboard; a later focus change is the person leaving.
    let onFilterSettled: (Bool) -> Void
    let onSelect: (TransformRow) -> Void
    let onClose: () -> Void
    let onClickOutside: () -> Void

    @State private var query = ""
    @State private var highlighted = 0
    @State private var pointer = PointerRest(at: .zero)
    @FocusState private var filterFocused: Bool

    private var filtered: [TransformGroup] {
        TransformCatalog.matching(groups, query: query, title: title)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: GanchoTokens.Radius.lg, style: .continuous)
        let filtered = self.filtered
        let rows = filtered.flatMap(\.rows)
        VStack(spacing: 0) {
            filter(rows)
            Divider()
            list(filtered, rows: rows).frame(maxHeight: .infinity, alignment: .top)
            Divider()
            footer
        }
        .frame(maxWidth: 344, maxHeight: .infinity)
        // Opaque panel graphite, not stark white card: matches the main surface.
        .background(GanchoTokens.Palette.surface(.panel), in: shape)
        .overlay {
            shape.strokeBorder(
                GanchoTokens.Palette.hairline2, lineWidth: GanchoTokens.Stroke.hairline
            )
            .allowsHitTesting(false)
        }
        .clipShape(shape)
        .ganchoElevation(.overlay, cornerRadius: GanchoTokens.Radius.lg)
        // Return runs the highlight, so it starts on a row that can run.
        .onChange(of: query, initial: true) { _, _ in
            pointer = PointerRest(at: NSEvent.mouseLocation)
            highlighted = rows.firstIndex(where: isEnabled) ?? 0
        }
        .background { ClickOutsideMonitor { if isOpen() { onClickOutside() } } }
        // A field still being inserted drops a focus request, so ask until it takes:
        // about two seconds, longer while the main thread is busy.
        .task {
            for _ in 0..<120 {
                guard isOpen(), !Task.isCancelled, !filterFocused else { return }
                filterFocused = true
                try? await Task.sleep(for: .milliseconds(16))
            }
            if isOpen(), !filterFocused { onFilterSettled(false) }
        }
        .onChange(of: filterFocused) { _, focused in
            if focused, isOpen() { onFilterSettled(true) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Actions"))
        .accessibilityAddTraits(.isModal)
        .accessibilityIdentifier("transform-popover")
    }

    private func filter(_ rows: [TransformRow]) -> some View {
        HStack(spacing: GanchoTokens.Spacing.xs) {
            Image(systemName: "magnifyingglass")
                .panelFont(size: 13, .regular)
                .foregroundStyle(GanchoTokens.Palette.ink3)
                .accessibilityHidden(true)
            TextField("Filter actions", text: $query)
                .textFieldStyle(.plain)
                .ganchoCaret()
                .focused($filterFocused)
                .accessibilityIdentifier("transform-filter")
                .onKeyPress(.downArrow, phases: [.down, .repeat]) { _ in move(1, in: rows) }
                .onKeyPress(.upArrow, phases: [.down, .repeat]) { _ in move(-1, in: rows) }
                .onKeyPress(.return) {
                    guard rows.indices.contains(highlighted), isEnabled(rows[highlighted])
                    else { return .handled }
                    onSelect(rows[highlighted])
                    return .handled
                }
                // Tab and ⇧Tab too: they can land where no focus change says to close.
                .onKeyPress(keys: [.escape, .tab, "\u{19}"]) { _ in
                    // Closed next turn, so esc never reaches the panel behind and hides it.
                    Task { @MainActor in
                        await Task.yield()
                        onClose()
                    }
                    return .handled
                }
            if !query.isEmpty {
                IconActionButton(
                    "Clear search", systemImage: "xmark.circle.fill",
                    identifier: "transform-filter-clear"
                ) {
                    query = ""
                }
                .foregroundStyle(.secondary)
            }
        }
        .panelFont(.callout, .regular)
        .padding(.horizontal, GanchoTokens.Spacing.sm)
        .padding(.vertical, 9)
    }

    private var footer: some View {
        HStack(spacing: GanchoTokens.Spacing.xs) {
            Label("Runs on your Mac", systemImage: "lock.shield")
            Spacer(minLength: 0)
            Text(verbatim: footnote).lineLimit(1)
        }
        .panelFont(size: 11, .regular)
        .foregroundStyle(GanchoTokens.Palette.ink3)
        .padding(.horizontal, GanchoTokens.Spacing.sm)
        .padding(.vertical, 7)
        .background(GanchoTokens.Palette.controlFill.opacity(0.55))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("action-panel-footer")
    }

    private func list(_ filtered: [TransformGroup], rows: [TransformRow]) -> some View {
        let current = rows.indices.contains(highlighted) ? rows[highlighted] : nil
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(filtered.enumerated()), id: \.element.id) { groupIndex, group in
                        if groupIndex > 0 {
                            Divider()
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .tracksPointerRest($pointer)
                        }
                        let fullGroup = groups.first { $0.kind == group.kind } ?? group
                        HStack(spacing: 6) {
                            groupTitle(fullGroup)
                                .peekCaps()
                                .accessibilityAddTraits(.isHeader)
                            Spacer(minLength: 0)
                            if let count = groupCount(fullGroup) {
                                Text(verbatim: "\(count)")
                                    .panelFont(size: 11, design: .monospaced)
                                    .foregroundStyle(GanchoTokens.Palette.ink3)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.top, groupIndex == 0 ? 6 : 2)
                        .padding(.bottom, 4)
                        .tracksPointerRest($pointer)

                        ForEach(group.rows) { row in
                            if group.kind == .clip, row == .verb(.delete), group.rows.count > 1 {
                                Divider()
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .tracksPointerRest($pointer)
                            }
                            rowButton(row, isHighlighted: row == current)
                                .id(row.id)
                                .pointerHighlights($pointer) {
                                    guard isEnabled(row), let index = rows.firstIndex(of: row)
                                    else { return }
                                    highlighted = index
                                }
                        }
                    }
                    if rows.isEmpty {
                        Text("No matching actions")
                            .panelFont(.callout, .regular)
                            .foregroundStyle(.secondary)
                            .padding(GanchoTokens.Spacing.sm)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
            .onChange(of: highlighted) { _, index in
                guard rows.indices.contains(index) else { return }
                proxy.scrollTo(rows[index].id)
            }
        }
    }

    private func rowButton(_ row: TransformRow, isHighlighted: Bool) -> some View {
        let isDelete = row == .verb(.delete)
        let ink = isDelete ? GanchoTokens.Palette.danger : GanchoTokens.Palette.ink
        let rowKey = key(row)
        let showsReturn = isHighlighted && isEnabled(row)
        return Button {
            onSelect(row)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol(row))
                    .panelFont(size: 13, .regular)
                    .frame(width: 16)
                    .foregroundStyle(isDelete ? ink : GanchoTokens.Palette.ink2)
                Text(verbatim: title(row))
                    .panelFont(.callout, .regular)
                    .foregroundStyle(ink)
                    .lineLimit(1)
                Spacer(minLength: 0)
                // Return runs the highlighted row: the panel's one accent.
                if let rowKey, !(showsReturn && rowKey == "↩") {
                    KeyCap(rowKey).accessibilityHidden(true)
                }
                if showsReturn { ReturnKeyCap() }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                isHighlighted
                    ? AnyShapeStyle(GanchoTokens.Palette.selectionWash) : AnyShapeStyle(.clear),
                in: RoundedRectangle(cornerRadius: GanchoTokens.Radius.card, style: .continuous)
            )
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled(row))
        .accessibilityLabel(Text(verbatim: title(row)))
        .accessibilityValue(Text(verbatim: rowKey ?? ""))
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
        .accessibilityIdentifier(row.panelIdentifier)
    }

    private func move(_ delta: Int, in rows: [TransformRow]) -> KeyPress.Result {
        pointer = PointerRest(at: NSEvent.mouseLocation)
        highlighted = TransformCatalog.movedHighlight(
            highlighted, by: delta, count: rows.count
        ) { isEnabled(rows[$0]) }
        return .handled
    }
}

/// Reports a click beside this view in its own window, even one that moves no focus.
private struct ClickOutsideMonitor: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView() }
    func updateNSView(_ view: MonitorView, context: Context) { view.action = action }

    final class MonitorView: NSView {
        var action: () -> Void = {}
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            monitor.map(NSEvent.removeMonitor)
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) {
                [weak self] event in
                guard let self, event.window === window,
                    !bounds.contains(convert(event.locationInWindow, from: nil))
                else { return event }
                // Next turn, so the scrim still keeps this click from the peek under it.
                Task { @MainActor in self.action() }
                return event
            }
        }
    }
}
