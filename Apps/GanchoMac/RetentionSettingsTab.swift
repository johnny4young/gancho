import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

struct RetentionSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var forgetWindow: ForgetRecentWindow = .fifteenMinutes
    @State private var forgettable: [ClipItem] = []
    @State private var forgetRevision = 0

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                RetentionTimelineCard(policy: model.retentionPolicy)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }

            SettingsSection("History") {
                Picker("Keep history for", selection: $model.retentionPolicy.global) {
                    windowOptions
                }
                Picker(
                    "Images", selection: perKindBinding(.image)
                ) { windowOptionsWithDefault }
                .accessibilityIdentifier("retention-images-picker")
                Picker(
                    "Text", selection: perKindBinding(.text)
                ) { windowOptionsWithDefault }
                .accessibilityIdentifier("retention-text-picker")
                Text(
                    "A per-type limit overrides the global window. Pinned clips and boards never expire."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
            }

            SettingsSection("Sensitive items") {
                Picker(
                    "Sensitive items expire after",
                    selection: $model.retentionPolicy.sensitiveLifetime
                ) {
                    Text("5 minutes").tag(TimeInterval(300))
                    Text("10 minutes").tag(TimeInterval(600))
                    Text("30 minutes").tag(TimeInterval(1800))
                }
                Text(
                    // swiftlint:disable:next line_length
                    "Detected secrets — passwords, keys, cards — always follow this limit. A safety guard you can shorten but not extend."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
            }

            SettingsSection("Forget recent clips") {
                Picker("Copied in the last", selection: $forgetWindow) {
                    Text("5 minutes").tag(ForgetRecentWindow.fiveMinutes)
                    Text("15 minutes").tag(ForgetRecentWindow.fifteenMinutes)
                    Text("1 hour").tag(ForgetRecentWindow.hour)
                }
                .accessibilityIdentifier("forget-recent-window")
                HStack {
                    Text(forgettable.isEmpty ? "Nothing to forget" : "\(forgettable.count) clips")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("forget-recent-count")
                    Spacer()
                    Button("Forget \(forgettable.count) clips", role: .destructive) {
                        model.forget(forgettable)
                        forgetRevision += 1
                    }
                    .disabled(forgettable.isEmpty)
                    .accessibilityIdentifier("forget-recent-button")
                }
                Text(
                    "Pins, boards and snippets stay. Undo brings the clips back for a few seconds."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding(GanchoTokens.Spacing.md)
        .task(
            id: ForgetRefresh(
                window: forgetWindow, revision: forgetRevision,
                pending: model.pendingDeletionIDs.count)
        ) {
            forgettable = await model.forgettableClips(forgetWindow)
        }
        .task {
            // New copies join the window.
            for await _ in StoreChangeCoalescer().batches(of: model.storeChanges.subscribe()) {
                forgetRevision += 1
            }
        }
        .task {
            // Old copies age out of it.
            while (try? await Task.sleep(for: .seconds(30))) != nil {
                forgetRevision += 1
            }
        }
    }

    private struct ForgetRefresh: Equatable {
        let window: ForgetRecentWindow
        let revision: Int
        let pending: Int
    }

    @ViewBuilder private var windowOptions: some View {
        Text("24 hours").tag(RetentionPolicy.Window.day)
        Text("7 days").tag(RetentionPolicy.Window.week)
        Text("30 days").tag(RetentionPolicy.Window.month)
        Text("90 days").tag(RetentionPolicy.Window.quarter)
        Text("6 months").tag(RetentionPolicy.Window.halfYear)
        Text("1 year").tag(RetentionPolicy.Window.year)
        Text("Forever").tag(RetentionPolicy.Window.never)
    }

    @ViewBuilder private var windowOptionsWithDefault: some View {
        Text("Use global").tag(RetentionPolicy.Window?.none)
        Text("24 hours").tag(RetentionPolicy.Window?.some(.day))
        Text("7 days").tag(RetentionPolicy.Window?.some(.week))
        Text("30 days").tag(RetentionPolicy.Window?.some(.month))
        Text("90 days").tag(RetentionPolicy.Window?.some(.quarter))
        Text("6 months").tag(RetentionPolicy.Window?.some(.halfYear))
        Text("1 year").tag(RetentionPolicy.Window?.some(.year))
    }

    private func perKindBinding(_ kind: ClipContentKind) -> Binding<RetentionPolicy.Window?> {
        Binding(
            get: { model.retentionPolicy.perKind[kind] },
            set: { model.retentionPolicy.perKind[kind] = $0 })
    }
}

/// Every lifetime in one line, shortest first; a picker change moves its marker.
private struct RetentionTimelineCard: View {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.locale) private var locale
    let policy: RetentionPolicy

    var body: some View {
        let markers = RetentionTimeline.markers(for: policy)
        VStack(alignment: .leading, spacing: 18) {
            GeometryReader { proxy in
                ZStack(alignment: .topLeading) {
                    Capsule()
                        .fill(GanchoTokens.Palette.hairline2)
                        .frame(height: 3)
                        .offset(y: 6)
                    ForEach(Array(markers.enumerated()), id: \.offset) { index, marker in
                        let fraction = RetentionTimeline.position(of: index, in: markers.count)
                        let labelWidth = Self.labelWidth(
                            count: markers.count, track: proxy.size.width)
                        markerView(marker, alignment: alignment(fraction))
                            .frame(width: labelWidth, alignment: alignment(fraction))
                            .offset(
                                x: offset(fraction, width: proxy.size.width, label: labelWidth))
                    }
                }
            }
            .frame(height: 48)
            Text(
                // swiftlint:disable:next line_length
                "Change a picker below and its marker moves. Older clips are deleted on this Mac and, when sync is on, on your other devices."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 14)
        .background(.background, in: RoundedRectangle(cornerRadius: GanchoTokens.Radius.md))
        .overlay(
            RoundedRectangle(cornerRadius: GanchoTokens.Radius.md)
                .strokeBorder(
                    contrast == .increased
                        ? GanchoTokens.Palette.hairline2 : GanchoTokens.Palette.hairline,
                    lineWidth: GanchoTokens.Stroke.hairline
                )
                .allowsHitTesting(false)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Retention timeline"))
        .accessibilityIdentifier("retention-timeline")
    }

    private func alignment(_ fraction: Double) -> Alignment {
        fraction == 0 ? .leading : fraction == 1 ? .trailing : .center
    }

    /// The marker's frame starts where its label must sit for the dot to land on `fraction`.
    private func offset(_ fraction: Double, width: CGFloat, label: CGFloat) -> CGFloat {
        let x = width * fraction
        return fraction == 0 ? 0 : fraction == 1 ? x - label : x - label / 2
    }

    /// Wide enough for one line with few markers; narrower, wrapping, as they crowd.
    /// An end label leans inward, so its neighbour must fit one and a half labels.
    static func labelWidth(count: Int, track: CGFloat) -> CGFloat {
        guard count > 1 else { return 160 }
        return min(160, max((track / CGFloat(count - 1) - 8) / 1.5, 48))
    }

    private func markerView(_ marker: RetentionTimeline.Marker, alignment: Alignment) -> some View {
        VStack(alignment: alignment.horizontal, spacing: 4) {
            Circle()
                .fill(color(marker))
                .frame(width: 16, height: 16)
                .overlay(Circle().strokeBorder(.background, lineWidth: 3))
                .overlay(Circle().strokeBorder(.separator, lineWidth: 1))
            Text(verbatim: label(marker))
                .font(.caption2.weight(.bold))
                .foregroundStyle(ink(marker))
                .lineLimit(2)
                .multilineTextAlignment(
                    alignment == .leading ? .leading : alignment == .trailing ? .trailing : .center
                )
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("retention-marker")
    }

    private func label(_ marker: RetentionTimeline.Marker) -> String {
        let groups = marker.groups.map { group in
            switch group {
            case .secrets: String(localized: LocalizedStringResource("secrets", locale: locale))
            case .images: String(localized: LocalizedStringResource("images", locale: locale))
            case .text: String(localized: LocalizedStringResource("text", locale: locale))
            case .everything:
                String(localized: LocalizedStringResource("everything else", locale: locale))
            case .keptForever:
                String(localized: LocalizedStringResource("pins, boards", locale: locale))
            }
        }
        return
            "\(Self.duration(marker.lifetime, locale: locale)) · \(groups.joined(separator: ", "))"
    }

    static func duration(_ lifetime: TimeInterval?, locale: Locale = .current) -> String {
        guard let lifetime else {
            return String(localized: LocalizedStringResource("never", locale: locale))
        }
        let minutes = Int(lifetime / 60)
        if minutes < 60 {
            return String(localized: LocalizedStringResource("\(minutes) min", locale: locale))
        }
        let days = Int(lifetime / 86_400)
        if days < 1 {
            return String(localized: LocalizedStringResource("\(minutes / 60) h", locale: locale))
        }
        if days.isMultiple(of: 365) {
            return String(localized: LocalizedStringResource("\(days / 365) y", locale: locale))
        }
        if days >= 180, days.isMultiple(of: 30) {
            return String(localized: LocalizedStringResource("\(days / 30) mo", locale: locale))
        }
        return String(localized: LocalizedStringResource("\(days) d", locale: locale))
    }

    private func color(_ marker: RetentionTimeline.Marker) -> Color {
        let first = marker.groups.first
        switch first {
        case .secrets: return GanchoTokens.Palette.danger
        case .text: return GanchoTokens.Palette.ink3
        case .images, .everything: return GanchoTokens.Palette.ink2
        case .keptForever, nil: return Color.primary
        }
    }

    private func ink(_ marker: RetentionTimeline.Marker) -> AnyShapeStyle {
        switch marker.groups.first {
        case .secrets: AnyShapeStyle(GanchoTokens.Palette.danger)
        case .text: AnyShapeStyle(GanchoTokens.Palette.ink3)
        case .images, .everything: AnyShapeStyle(GanchoTokens.Palette.ink2)
        case .keptForever, nil: AnyShapeStyle(.primary)
        }
    }
}
