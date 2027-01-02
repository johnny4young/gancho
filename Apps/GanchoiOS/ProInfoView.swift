import ClipboardCore
import GanchoAI
import GanchoDesign
import GanchoKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WidgetKit

/// The honest Pro screen for iOS — what Pro unlocks, the current free/Pro
/// state, and native StoreKit 2 purchase/restore controls so a free-tier limit
/// no longer dead-ends on a note that vanishes.
/// Reachable from Settings and surfaced automatically when a limit is hit.
struct ProInfoView: View {
    @Environment(IOSAppModel.self) private var model
    @State private var busyAction: Action?
    @State private var statusNote: String?
    private let copy = PaywallCopy.standard

    private enum Action: Equatable {
        case purchase(ProProduct.Plan)
        case restore
    }

    /// The root control tint reads as disabled in dark, and an explicit color
    /// needs its own busy dimming.
    private var actionInk: Color {
        busyAction == nil ? GanchoTokens.Palette.ink : GanchoTokens.Palette.ink3
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: GanchoTokens.Spacing.sm) {
                    Image(
                        systemName: model.tier == .pro ? "checkmark.seal.fill" : "seal"
                    )
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(
                        model.tier == .pro
                            ? AnyShapeStyle(GanchoTokens.Palette.ink2)
                            : AnyShapeStyle(.secondary))
                    Text(
                        model.tier == .pro
                            ? "You’re on Gancho Pro" : "You’re on the free plan"
                    )
                    .font(.headline)
                }
            }
            if model.tier == .pro {
                Section("iCloud sync") { IOSSyncToggle() }
            }
            Section("What Pro unlocks") {
                ForEach(copy.proPoints, id: \.self) { point in
                    Label(LocalizedStringKey(point), systemImage: "checkmark")
                        .font(.callout)
                }
            }
            if model.tier != .pro {
                Section {
                    if model.isPurchaseAvailable {
                        ForEach(ProCatalog.all) { product in
                            Button {
                                Task { await buy(product.plan) }
                            } label: {
                                if busyAction == .purchase(product.plan) {
                                    ProgressView()
                                } else {
                                    Label(
                                        LocalizedStringKey("Upgrade — \(product.displayName)"),
                                        systemImage: "star.fill"
                                    )
                                    .foregroundStyle(actionInk)
                                }
                            }
                            .disabled(busyAction != nil)
                            .accessibilityIdentifier("upgrade-\(product.plan.rawValue)")
                        }
                    } else {
                        Text("In-app purchases are unavailable on this device.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("iap-unavailable")
                    }
                    Button {
                        Task { await restore() }
                    } label: {
                        if busyAction == .restore {
                            ProgressView()
                        } else {
                            Label("Restore purchase", systemImage: "arrow.clockwise")
                                .foregroundStyle(actionInk)
                        }
                    }
                    .disabled(busyAction != nil)
                    .accessibilityIdentifier("restore-purchase")
                    if let statusNote {
                        Text(LocalizedStringKey(statusNote))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("pro-status-note")
                    }
                } footer: {
                    Text("Gancho Pro is a one-time purchase. Free stays free, forever.")
                }
            }
        }
        .navigationTitle("Gancho Pro")
        .accessibilityIdentifier("pro-info")
    }

    private func buy(_ plan: ProProduct.Plan) async {
        busyAction = .purchase(plan)
        statusNote = nil
        let outcome = await model.buyPlan(plan)
        busyAction = nil
        statusNote = StorePurchaseFeedback.message(for: outcome)
    }

    private func restore() async {
        busyAction = .restore
        statusNote = nil
        let outcome = await model.restoreProResult()
        busyAction = nil
        statusNote = StorePurchaseFeedback.message(for: outcome)
    }
}
