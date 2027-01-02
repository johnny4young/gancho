import GanchoDesign
import GanchoKit
import SwiftUI

/// iCloud sync indicator shared by iPhone and iPad history lists. The steady
/// states (off, synced) show nothing; only transient and actionable states
/// surface here.
struct SyncStatusSection: View {
    @Environment(IOSAppModel.self) private var model

    var body: some View {
        switch model.syncStatus {
        case .idle, .upToDate:
            EmptyView()
        case .syncing:
            syncRow(Text("Syncing…"), "arrow.triangle.2.circlepath")
        case .pending(let count):
            syncRow(
                Text("\(Text("Waiting to sync")) · \(String(count))"), "arrow.up.circle")
        case .paused(let cause):
            syncRow(
                Text(causeText(cause)), "pause.circle", tint: GanchoTokens.Palette.ink2,
                wayOut: cause == .iCloudDataDeleted ? .turnOn : .retry)
        case .failed(let cause):
            syncRow(
                Text(causeText(cause)), "exclamationmark.icloud",
                tint: GanchoTokens.Palette.danger, wayOut: .retry)
        }
    }

    private enum WayOut { case retry, turnOn }

    private func syncRow(
        _ text: Text, _ symbol: String, tint: Color = .secondary, wayOut: WayOut? = nil
    ) -> some View {
        Section {
            HStack {
                Label {
                    text
                } icon: {
                    // Synced and paused stay neutral, failed is red; the glyph tells them apart.
                    Image(systemName: symbol).foregroundStyle(ReadableInk(base: tint))
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                // A paused/failed sync was informational only; give it a way out.
                if let wayOut {
                    Spacer(minLength: GanchoTokens.Spacing.sm)
                    Group {
                        switch wayOut {
                        case .retry:
                            Button("Retry") { model.syncNow() }
                                .accessibilityIdentifier("sync-retry")
                        case .turnOn:
                            Button("Turn on sync") { model.setSyncOptIn(.enabled) }
                                .accessibilityIdentifier("sync-turn-on")
                        }
                    }
                    .font(.footnote)
                    .ganchoTextButton()
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("sync-status")
        }
    }

    private func causeText(_ cause: SyncInterruption) -> LocalizedStringKey {
        switch cause {
        case .iCloudFull: "iCloud storage is full"
        case .iCloudDataDeleted: "iCloud data was deleted"
        case .notSignedIn: "Not signed in to iCloud"
        case .offline: "No internet connection"
        case .unknown: "Sync error"
        }
    }
}

extension CaptureView {
    var syncStatusSection: some View { SyncStatusSection() }
}

/// Asked once: before anything uploads on a device that never synced, whether
/// to keep going on one that already did, and again after a purge.
struct SyncOptInAlert: ViewModifier {
    let model: IOSAppModel

    private var alreadySyncing: Bool { model.syncOptIn == .alreadySyncing }

    private var title: LocalizedStringKey {
        switch model.syncOptIn {
        case .alreadySyncing: "Keep iCloud sync on?"
        case .pausedAfterPurge: "iCloud data was deleted"
        default: "Sync this device with iCloud?"
        }
    }

    func body(content: Content) -> some View {
        content.alert(
            title,
            isPresented: Binding(
                get: { model.isSyncOptInPromptPresented },
                set: { if !$0 { model.isSyncOptInPromptPresented = false } })
        ) {
            Button(alreadySyncing ? "Keep syncing" : "Turn on sync") {
                model.setSyncOptIn(.enabled)
            }
            Button(alreadySyncing ? "Turn off sync" : "Not now", role: .cancel) {
                model.setSyncOptIn(.disabled)
            }
        } message: {
            if model.syncOptIn == .pausedAfterPurge {
                Text(
                    // swiftlint:disable:next line_length
                    "Gancho stopped syncing. Your clips and boards are still on this device, and turning sync on uploads them to iCloud again."
                )
            } else if alreadySyncing {
                Text(
                    // swiftlint:disable:next line_length
                    "This device already syncs its clips and boards with your private iCloud database. You can change this later in the Privacy Center."
                )
            } else {
                Text(
                    // swiftlint:disable:next line_length
                    "Pro includes sync, and it stays off until you turn it on. Your clips and boards would upload to your private iCloud database. Clips marked as secret stay on this device. You can change this later in the Privacy Center."
                )
            }
        }
    }
}
