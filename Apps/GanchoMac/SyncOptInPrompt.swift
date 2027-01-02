import GanchoDesign
import GanchoKit
import SwiftUI

/// The panel's one question about iCloud sync. A Mac that never synced is asked
/// before anything uploads; one that already did is asked whether to keep going;
/// one whose iCloud data was deleted is asked before it uploads again.
struct SyncOptInPrompt: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var openGeneration: Int = 0
    @State private var pendingClips: Int?

    private var alreadySyncing: Bool { model.syncOptIn == .alreadySyncing }

    var body: some View {
        if model.isSyncOptInPromptPresented {
            ZStack {
                Color.black.opacity(0.18)
                    .contentShape(Rectangle())
                card
            }
            .task(id: openGeneration) {
                pendingClips = try? await model.grdbForEngines?.pendingUploadCount()
            }
            .transition(
                GanchoMotion.travel(
                    .opacity.combined(with: .scale(scale: 0.96)), reduceMotion: reduceMotion))
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.md) {
            Label(title, systemImage: "icloud")
                .panelFont(.headline)
            explanation
                .panelFont(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if model.syncOptIn == .notAsked, let pendingClips {
                Text("Clips that would upload: \(pendingClips)")
                    .panelFont(.callout)
                    .accessibilityIdentifier("sync-opt-in-clip-count")
            }
            HStack {
                Button(alreadySyncing ? "Turn off sync" : "Not now") {
                    model.setSyncOptIn(.disabled)
                }
                .accessibilityIdentifier("sync-opt-in-decline")
                Button(alreadySyncing ? "Keep syncing" : "Turn on sync") {
                    model.setSyncOptIn(.enabled)
                }
                .accessibilityIdentifier("sync-opt-in-accept")
            }
            .buttonStyle(GanchoButtonStyle(.secondary))
        }
        .padding(GanchoTokens.Spacing.lg)
        .frame(width: 480)
        .ganchoSurface(radius: GanchoTokens.Radius.lg)
        .ganchoElevation(.overlay, cornerRadius: GanchoTokens.Radius.lg)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityIdentifier("sync-opt-in-prompt")
    }

    private var title: LocalizedStringKey {
        switch model.syncOptIn {
        case .alreadySyncing: "Keep iCloud sync on?"
        case .pausedAfterPurge: "iCloud data was deleted"
        default: "Sync this Mac with iCloud?"
        }
    }

    private var explanation: Text {
        if model.syncOptIn == .pausedAfterPurge {
            Text(
                // swiftlint:disable:next line_length
                "Gancho stopped syncing. Your clips and boards are still on this Mac, and turning sync on uploads them to iCloud again."
            )
        } else if alreadySyncing {
            Text(
                // swiftlint:disable:next line_length
                "This Mac already syncs its clips and boards with your private iCloud database. You can change this later in Settings › Privacy."
            )
        } else {
            Text(
                // swiftlint:disable:next line_length
                "Pro includes sync, and it stays off until you turn it on. Your clips and boards would upload to your private iCloud database. Clips marked as secret stay on this Mac. You can change this later in Settings › Privacy."
            )
        }
    }
}
