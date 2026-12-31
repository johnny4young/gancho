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
        case .paused(.iCloudDataDeleted):
            Section {
                HStack {
                    Label {
                        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xxs) {
                            Text(causeText(.iCloudDataDeleted))
                            Text("Local clips stay on this device.")
                                .font(.caption)
                        }
                    } icon: {
                        Image(systemName: "pause.circle")
                            .foregroundStyle(ReadableInk(base: GanchoTokens.Palette.ink2))
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    Spacer(minLength: GanchoTokens.Spacing.sm)
                    Button("Resume") { model.setSyncOptIn(.enabled) }
                        .font(.footnote)
                        .ganchoTextButton()
                        .accessibilityIdentifier("sync-resume")
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("sync-status")
            }
        case .paused(let cause):
            syncRow(
                Text(causeText(cause)), "pause.circle", tint: GanchoTokens.Palette.ink2,
                retry: true)
        case .failed(let cause):
            syncRow(
                Text(causeText(cause)), "exclamationmark.icloud",
                tint: GanchoTokens.Palette.danger, retry: true)
        }
    }

    private func syncRow(
        _ text: Text, _ symbol: String, tint: Color = .secondary, retry: Bool = false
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
                if retry {
                    Spacer(minLength: GanchoTokens.Spacing.sm)
                    Button("Retry") { model.syncNow() }
                        .font(.footnote)
                        .ganchoTextButton()
                        .accessibilityIdentifier("sync-retry")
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

/// Asked once: before anything uploads on a device that never synced, and
/// whether to keep going on one that already did.
struct SyncOptInAlert: ViewModifier {
    let model: IOSAppModel

    private var alreadySyncing: Bool { model.syncOptIn == .alreadySyncing }

    func body(content: Content) -> some View {
        content.alert(
            alreadySyncing ? "Keep iCloud sync on?" : "Sync this device with iCloud?",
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
            if alreadySyncing {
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
