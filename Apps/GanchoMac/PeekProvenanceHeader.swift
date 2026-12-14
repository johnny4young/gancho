import AppKit
import GanchoDesign
import GanchoKit
import SwiftUI

/// Whether a clip has reached iCloud, for the peek's sync fact.
enum PeekSyncState: Equatable {
    case synced, waiting
}

/// Re-reads the sync fact when the selection or the engine's status changes.
struct PeekSyncStateKey: Equatable {
    let id: UUID
    let status: SyncStatus
}

/// The provenance caption: kind, source app, age, boards, sync state and
/// expiry on one line. A masked clip shows only its kind and expiry, like its
/// row; with previews hidden it says the kind is all there is.
struct PeekProvenanceHeader: View {
    enum Disclosure {
        case full, masked, kindOnly
    }

    let item: ClipItem
    let boards: [Pinboard]
    let syncState: PeekSyncState?
    let disclosure: Disclosure
    /// Off when the peek's own countdown already shows the expiry.
    var showsExpiry = true

    /// A label that changes while a context menu is open re-lays out the panel
    /// and closes the submenu, so the labels hold this date until it ends.
    @State private var menuTrackingDepth = 0
    @State private var frozenMenuDate: Date?

    private struct Fact: Identifiable {
        let id: String
        let text: Text
        var ink = AnyShapeStyle(GanchoTokens.Palette.ink3)
    }

    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(Array(facts.enumerated()), id: \.element.id) { index, fact in
                HStack(spacing: 6) {
                    if index > 0 { Text(verbatim: "·").accessibilityHidden(true) }
                    fact.text
                        .foregroundStyle(fact.ink)
                        .lineLimit(1)
                        .accessibilityIdentifier(fact.id)
                }
            }
        }
        .peekCaps()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("peek-provenance")
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) {
            _ in
            if menuTrackingDepth == 0 {
                frozenMenuDate = Date()
            }
            menuTrackingDepth += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) {
            _ in
            menuTrackingDepth = max(0, menuTrackingDepth - 1)
            if menuTrackingDepth == 0 {
                frozenMenuDate = nil
            }
        }
    }

    private var facts: [Fact] {
        var facts = [Fact(id: "peek-kind", text: Text(item.kind.cardName))]
        if disclosure == .kindOnly {
            return facts + [Fact(id: "peek-kind-only", text: Text("Kind only"))]
        }
        if disclosure == .full {
            if let bundleID = item.sourceAppBundleID {
                facts.append(
                    Fact(
                        id: "peek-source-app",
                        text: Text(verbatim: SourceApp.displayName(forBundleID: bundleID))))
            }
            facts.append(Fact(id: "peek-age", text: ageText))
            if !boards.isEmpty {
                facts.append(
                    Fact(
                        id: "peek-boards", text: boards.count == 1 ? Text("Board") : Text("Boards"))
                )
            }
            facts += boards.map {
                Fact(id: "peek-board-\($0.id.uuidString)", text: $0.displayTitle)
            }
            switch syncState {
            case .synced: facts.append(Fact(id: "peek-sync-state", text: Text("Synced")))
            case .waiting: facts.append(Fact(id: "peek-sync-state", text: Text("Waiting to sync")))
            case nil: break
            }
        }
        if showsExpiry, let expiresAt = item.expiresAt {
            let text =
                expiresAt <= frozenMenuDate ?? .now
                ? Text("Expired") : Text("Expires \(relativeText(to: expiresAt))")
            facts.append(
                Fact(
                    id: "peek-expiry", text: text,
                    ink: AnyShapeStyle(GanchoTokens.Palette.warningInk)))
        }
        return facts
    }

    private var ageText: Text {
        item.createdAt > frozenMenuDate ?? .now
            ? Text(item.createdAt, format: .dateTime.day().month().year())
            : relativeText(to: item.createdAt)
    }

    /// Reads "now" for the first minute, like `ClipCard`, instead of ticking
    /// every second, and holds still while a menu is open.
    private func relativeText(to date: Date) -> Text {
        let style = SystemFormatStyle.DateReference(to: date, maxFieldCount: 1)
        guard let frozenMenuDate else { return Text(.currentDate, format: style) }
        return Text(frozenMenuDate.formatted(style))
    }
}

extension View {
    /// The peek's captions and part labels: small mono capitals, letter-spaced.
    func peekCaps(size: CGFloat = 10) -> some View {
        panelFont(size: size, .medium, design: .monospaced)
            .tracking(size * 0.09)
            .textCase(.uppercase)
            .foregroundStyle(GanchoTokens.Palette.ink3)
    }
}
