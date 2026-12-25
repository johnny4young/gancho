import GanchoDesign
import GanchoKit
import SwiftUI

/// On-device intelligence on iPhone (mirrors macOS `IntelligenceView`): the
/// pipeline a clip flows through at capture, and a toggle per enrichment stage.
/// Every toggle gates a REAL stage in `IOSAppModel.ingest`; the deterministic
/// tier-0 classifier is always on. Toggles are per-device and never sync. Zero
/// network, every tier.
struct IOSIntelligenceView: View {
    @Environment(IOSAppModel.self) private var model

    private struct Stage: Identifiable {
        let symbol: String
        let tint: Color
        let title: LocalizedStringKey
        let sub: LocalizedStringKey
        var id: String { symbol }
    }

    private var stages: [Stage] {
        [
            .init(
                symbol: "doc.on.clipboard", tint: GanchoTokens.Palette.kindTint(for: .text),
                title: "Capture", sub: "Clip enters"),
            .init(
                symbol: "wand.and.stars", tint: GanchoTokens.Palette.kindTint(for: .uuid),
                title: "Tier 0 · Rules", sub: "<5 ms · always on"),
            .init(
                symbol: "sparkles", tint: GanchoTokens.Palette.ink2,
                title: "Tier 1 · Apple Intelligence", sub: "Titles · fallback-safe"),
            .init(
                symbol: "lock", tint: GanchoTokens.Palette.kindTint(for: .secret),
                title: "Sensitive check", sub: "Mask + expire"),
            .init(
                symbol: "magnifyingglass", tint: GanchoTokens.Palette.kindTint(for: .url),
                title: "Indexed", sub: "FTS + embeddings")
        ]
    }

    private var secretGroups: [SecretDetectionGroup] { SecretDetectionGroup.allCases }

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                pipeline
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }

            Section {
                featureRow(
                    "wand.and.stars", GanchoTokens.Palette.kindTint(for: .uuid),
                    "Smart classification",
                    // swiftlint:disable:next line_length
                    "A deterministic classifier tags each clip in under 5 ms — JWT, JSON, color, card, URL… — with zero network. Drives previews, developer actions, and masking.",
                    alwaysOn: true)
                toggleRow(
                    "sparkles", GanchoTokens.Palette.ink2, "Smarter titles",
                    // swiftlint:disable:next line_length
                    "Apple Intelligence writes a short, specific title on-device, falling back to heuristics on any failure — and never puts a secret in a title.",
                    isOn: $model.intelligence.intelligentTitles)
                toggleRow(
                    "magnifyingglass", GanchoTokens.Palette.kindTint(for: .url),
                    "Semantic retrieval",
                    // swiftlint:disable:next line_length
                    "Builds a local 512-dim index for Ask your clipboard and board suggestions. Main history search stays exact, fuzzy, and regex.",
                    isOn: $model.intelligence.semanticSearch)
                toggleRow(
                    "photo", GanchoTokens.Palette.kindTint(for: .image),
                    "Searchable screenshots",
                    // swiftlint:disable:next line_length
                    "On-device OCR reads text out of image clips and adds it to the full-text index, so a screenshot is findable by the words inside it.",
                    isOn: $model.intelligence.searchableScreenshots)
                toggleRow(
                    "sparkles", GanchoTokens.Palette.ink2, "Smart paste",
                    // swiftlint:disable:next line_length
                    "Rewrite a clip before pasting — summarize, fix grammar, change tone, pull key points, or redact PII. Model-backed rewrites use Apple Intelligence on-device; deterministic redaction needs no model.",
                    isOn: $model.intelligence.smartPaste)
                toggleRow(
                    "square.stack", GanchoTokens.Palette.kindTint(for: .fileReference),
                    "Suggest boards",
                    // swiftlint:disable:next line_length
                    "When a clip looks like ones you've filed before, gancho suggests the board it probably belongs to — one tap to file it. On-device, never automatic.",
                    isOn: $model.intelligence.autoBoard)
            } header: {
                Text("Intelligence features")
            }

            Section {
                toggleRow(
                    "lock", GanchoTokens.Palette.kindTint(for: .secret),
                    "Detect & mask secrets",
                    // swiftlint:disable:next line_length
                    "If you copy a key by accident, gancho masks the preview (●●●● + last 4) and auto-expires it after 10 minutes. Deterministic, on-device.",
                    isOn: $model.intelligence.detectSecrets)
                if model.intelligence.detectSecrets {
                    secretChips
                    if model.intelligence.secretDetection.exceptionCount > 0 {
                        secretExceptionsRow
                    }
                }
            } header: {
                Text("Sensitive data")
            }

            Section {
                Label {
                    Text(
                        "Everything here runs on this iPhone. No clip text is ever sent to a server — gancho has none."
                    )
                    .font(.footnote)
                } icon: {
                    Image(systemName: "lock.shield")
                        .foregroundStyle(GanchoTokens.Palette.ink2)
                }
            }
        }
        .navigationTitle(Text("Intelligence"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("intelligence")
    }

    /// The capture pipeline — how a clip is understood, stage by stage.
    private var pipeline: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: GanchoTokens.Spacing.xs) {
                ForEach(Array(stages.enumerated()), id: \.offset) { index, stage in
                    VStack(spacing: 5) {
                        Image(systemName: stage.symbol)
                            .font(.system(size: 17))
                            .foregroundStyle(ReadableInk(base: stage.tint, onWash: 0.13))
                            .frame(width: 38, height: 38)
                            .background(stage.tint.opacity(0.13), in: .rect(cornerRadius: 11))
                            .accessibilityHidden(true)
                        Text(stage.title).font(.caption2.weight(.semibold))
                            .multilineTextAlignment(.center)
                        Text(stage.sub).font(.caption2).foregroundStyle(GanchoTokens.Palette.ink3)
                            .multilineTextAlignment(.center)
                    }
                    .frame(width: 92)
                    .accessibilityElement(children: .combine)
                    if index < stages.count - 1 {
                        Image(systemName: "chevron.right")
                            .font(.caption2).foregroundStyle(GanchoTokens.Palette.ink3)
                            .accessibilityHidden(true)
                    }
                }
            }
            .padding(GanchoTokens.Spacing.sm)
        }
    }

    private func featureRow(
        _ symbol: String, _ tint: Color, _ title: LocalizedStringKey,
        _ description: LocalizedStringKey, alwaysOn: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: GanchoTokens.Spacing.xs) {
                Image(systemName: symbol)
                    .foregroundStyle(ReadableInk(base: tint))
                    .frame(width: 20)
                    .accessibilityHidden(true)
                Text(title).font(.callout.weight(.medium))
                Spacer(minLength: 0)
                if alwaysOn {
                    Text("Always on")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(GanchoTokens.Palette.ink2)
                        .padding(.horizontal, GanchoTokens.Spacing.xs)
                        .padding(.vertical, 2)
                        .background(GanchoTokens.Palette.controlFill, in: Capsule())
                }
            }
            Text(description).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func toggleRow(
        _ symbol: String, _ tint: Color, _ title: LocalizedStringKey,
        _ description: LocalizedStringKey, isOn: Binding<Bool>
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: isOn) {
                HStack(spacing: GanchoTokens.Spacing.xs) {
                    Image(systemName: symbol)
                        .foregroundStyle(ReadableInk(base: tint))
                        .frame(width: 20)
                        .accessibilityHidden(true)
                    Text(title).font(.callout.weight(.medium))
                }
            }
            Text(description).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var secretChips: some View {
        FlowLayout(spacing: GanchoTokens.Spacing.xxs) {
            ForEach(secretGroups, id: \.self) { group in
                let isEnabled = model.intelligence.secretDetection.isEnabled(group)
                Button {
                    model.intelligence.secretDetection.setGroup(group, enabled: !isEnabled)
                } label: {
                    let chipContent = HStack(spacing: 4) {
                        Image(systemName: isEnabled ? "checkmark" : "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .contentTransition(.symbolEffect(.replace))
                            .accessibilityHidden(true)
                        Text(LocalizedStringKey(group.title))
                            .font(.caption2.weight(.semibold))
                    }
                    .padding(.horizontal, GanchoTokens.Spacing.xs)
                    .padding(.vertical, 3)

                    if isEnabled {
                        chipContent.ganchoTintedPill(GanchoTokens.Palette.danger, wash: 0.12)
                    } else {
                        chipContent
                            .foregroundStyle(GanchoTokens.Palette.ink2)
                            .background(GanchoTokens.Palette.controlFill, in: Capsule())
                            .overlay(
                                Capsule().strokeBorder(
                                    GanchoTokens.Palette.hairline,
                                    lineWidth: GanchoTokens.Stroke.hairline
                                )
                                .allowsHitTesting(false)
                            )
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(LocalizedStringKey(group.title)))
                .accessibilityValue(isEnabled ? Text("Enabled") : Text("Disabled"))
                .accessibilityHint(Text("Toggles detection for this category"))
                .accessibilityAddTraits(isEnabled ? .isSelected : [])
                .accessibilityIdentifier("intelligence-secret-group-\(group.rawValue)")
            }
        }
    }

    private var secretExceptionsRow: some View {
        HStack {
            Text("\(model.intelligence.secretDetection.exceptionCount) ignored items")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Reset") {
                model.clearSecretExceptions()
            }
            .accessibilityIdentifier("intelligence-clear-secret-exceptions")
        }
    }
}
