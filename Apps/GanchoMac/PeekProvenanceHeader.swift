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

    /// Tracks active AppKit menus (including nested submenus) so time-driven
    /// provenance labels freeze while a menu is open and cannot trigger a
    /// hosting-view re-layout that collapses the submenu.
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
            if showsExpiry, let expiresAt = item.expiresAt {
                HStack(spacing: 6) {
                    Text(verbatim: "·").accessibilityHidden(true)
                    PeekExpiryText(expiresAt: expiresAt, frozenDate: frozenMenuDate)
                        .foregroundStyle(GanchoTokens.Palette.warningInk)
                        .lineLimit(1)
                        .accessibilityIdentifier("peek-expiry")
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
        return facts
    }

    private var ageText: Text {
        if let frozen = frozenMenuDate {
            if item.createdAt > frozen {
                return Text(item.createdAt, format: .dateTime.day().month().year())
            }
            return Text(frozen.formatted(.reference(to: item.createdAt, maxFieldCount: 1)))
        }
        // Match ClipCard's reference style so fresh clips render "now" instead
        // of ticking every second while remaining frozen during menu tracking.
        return item.createdAt > .now
            ? Text(item.createdAt, format: .dateTime.day().month().year())
            : Text(.currentDate, format: .reference(to: item.createdAt, maxFieldCount: 1))
    }
}

/// Renders a clip's expiry without per-second ticks and swaps to "Expired" as
/// soon as `expiresAt` passes so it never flips into past-tense phrasing.
private struct PeekExpiryText: View {
    let expiresAt: Date
    let frozenDate: Date?

    var body: some View {
        if let frozen = frozenDate {
            if expiresAt <= frozen {
                Text("Expired")
            } else {
                Text(
                    "Expires \(Text(frozen.formatted(.reference(to: expiresAt, maxFieldCount: 1))))"
                )
            }
        } else {
            TimelineView(.explicit([expiresAt])) { context in
                if expiresAt <= context.date {
                    Text("Expired")
                } else {
                    Text(
                        "Expires \(Text(.currentDate, format: .reference(to: expiresAt, maxFieldCount: 1)))"
                    )
                }
            }
        }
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
