import CoreGraphics
import GanchoKit
import SwiftUI
import Testing

@testable import GanchoDesign

#if canImport(AppKit)
    import AppKit
#endif

@Suite("Panel display preferences")
struct PanelDisplayPreferencesTests {
    @Test("Text size resolves unknown or missing values to Standard")
    func textSizeResolution() {
        #expect(PanelTextSize.resolved(nil) == .standard)
        #expect(PanelTextSize.resolved("future-value") == .standard)
        #expect(PanelTextSize.resolved("small") == .small)
        #expect(PanelTextSize.resolved("standard") == .standard)
        #expect(PanelTextSize.resolved("comfortable") == .comfortable)
        #expect(PanelTextSize.resolved("large") == .large)
    }

    @Test("Text size scales monotonically across all four steps")
    func textScaleOrdering() {
        #expect(PanelTextSize.allCases == [.small, .standard, .comfortable, .large])
        #expect(PanelTextSize.small.scale == 0.9)
        #expect(PanelTextSize.standard.scale == 1)
        #expect(PanelTextSize.comfortable.scale == 1.1)
        #expect(PanelTextSize.large.scale == 1.25)
    }

    @Test("Zoom stepping clamps at the ends and reset returns to Standard")
    func textSizeZoomStepping() {
        #expect(PanelTextSize.small.zoomedOut == .small)
        #expect(PanelTextSize.small.zoomedIn == .standard)
        #expect(PanelTextSize.standard.zoomedOut == .small)
        #expect(PanelTextSize.standard.zoomedIn == .comfortable)
        #expect(PanelTextSize.comfortable.zoomedOut == .standard)
        #expect(PanelTextSize.comfortable.zoomedIn == .large)
        #expect(PanelTextSize.large.zoomedOut == .comfortable)
        #expect(PanelTextSize.large.zoomedIn == .large)
        for size in PanelTextSize.allCases {
            #expect(size.applying(.reset) == .standard)
            #expect(size.applying(.zoomIn) == size.zoomedIn)
            #expect(size.applying(.zoomOut) == size.zoomedOut)
        }
    }

    @Test("Zoom shortcuts follow the typed character on any keyboard layout")
    func zoomCommandMatching() {
        func zoom(
            _ chars: String, command: Bool = true, option: Bool = false, control: Bool = false
        ) -> PanelZoomCommand? {
            PanelZoomCommand.matching(
                charactersIgnoringModifiers: chars, command: command, option: option,
                control: control)
        }
        // Shift is not an input: AZERTY types 0 and - with it, US types + with it.
        #expect(zoom("=") == .zoomIn)
        #expect(zoom("+") == .zoomIn)
        #expect(zoom("-") == .zoomOut)
        #expect(zoom("0") == .reset)
        // US ⌘⇧- and ⌘⇧0 type "_" and ")", so they never zoom.
        #expect(zoom("_") == nil)
        #expect(zoom(")") == nil)
        #expect(zoom("a") == nil)
        #expect(zoom("=", command: false) == nil)
        #expect(zoom("=", option: true) == nil)
        #expect(zoom("-", control: true) == nil)
    }

    @Test("A zoom key is consumed only when the panel accepts it, and a held key steps once")
    @MainActor
    func zoomRequestHandling() {
        let declined = PanelZoomRequest(command: .zoomIn, isRepeat: true)
        #expect(!declined.handled, "a declined held key must reach the editor or sheet")

        let press = PanelZoomRequest(command: .zoomOut, isRepeat: false)
        #expect(press.accept() == .zoomOut)
        #expect(press.handled)

        let held = PanelZoomRequest(command: .zoomOut, isRepeat: true)
        #expect(held.accept() == nil)
        #expect(held.handled)
    }

    @Test("Display settings survive a settings export and import")
    func displaySettingsRoundTripThroughSnapshot() throws {
        let exported = PanelDisplaySettings(
            textSize: .comfortable, contentFont: .monospace, listDensity: .compact,
            movePastedToTop: true)
        let snapshot = SettingsSnapshot(
            retention: RetentionPolicy(), capturePreferencesJSON: Data(),
            appSettings: exported.appSettings)
        let imported = try SettingsSnapshot.decode(snapshot.encoded())

        let fresh = PanelDisplaySettings(
            textSize: .standard, contentFont: .geist, listDensity: .standard,
            movePastedToTop: false)
        #expect(fresh.merging(imported.appSettings) == exported)
        #expect(exported.merging([:]) == exported, "a missing key keeps the current value")
        #expect(
            exported.merging([PanelPasteBehavior.storageKey: "invalid"]).movePastedToTop,
            "an invalid value keeps the current preference")
    }

    @Test("A Large saved under the old scale becomes Comfortable once; a later Large stays")
    func legacyLargeMigratesOnce() throws {
        let suite = "panel-text-size-migration-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(PanelTextSize.large.rawValue, forKey: PanelTextSize.storageKey)
        PanelTextSize.migrateLegacyLarge(in: defaults)
        #expect(defaults.string(forKey: PanelTextSize.storageKey) == "comfortable")

        defaults.set(PanelTextSize.large.rawValue, forKey: PanelTextSize.storageKey)
        PanelTextSize.migrateLegacyLarge(in: defaults)
        #expect(defaults.string(forKey: PanelTextSize.storageKey) == "large")
    }

    @Test("A fresh install never gains a text size from the migration")
    func migrationLeavesUnsetSizeAlone() throws {
        let suite = "panel-text-size-fresh-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        PanelTextSize.migrateLegacyLarge(in: defaults)
        #expect(defaults.string(forKey: PanelTextSize.storageKey) == nil)
        #expect(defaults.bool(forKey: PanelTextSize.largeRescaleKey))
    }

    @Test("Importing a pre-rescale export maps Large to Comfortable; a current export keeps Large")
    func importMigratesLegacyLarge() {
        let current = PanelDisplaySettings(
            textSize: .standard, contentFont: .geist, listDensity: .standard)
        let legacy = [PanelTextSize.storageKey: PanelTextSize.large.rawValue]
        #expect(current.merging(legacy).textSize == .comfortable)

        let exported = PanelDisplaySettings(
            textSize: .large, contentFont: .geist, listDensity: .standard)
        #expect(current.merging(exported.appSettings).textSize == .large)
    }

    @Test("Content font resolves unknown or missing values to Geist and persists")
    func contentFontResolutionAndPersistence() throws {
        #expect(PanelContentFont.resolved(nil) == .geist)
        #expect(PanelContentFont.resolved("unknown") == .geist)
        #expect(PanelContentFont.resolved("geist") == .geist)
        #expect(PanelContentFont.resolved("system") == .system)
        #expect(PanelContentFont.resolved("monospace") == .monospace)

        let suite = "panel-content-font-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(PanelContentFont.storageKey == "panel-content-font")
        #expect(
            PanelContentFont.resolved(defaults.string(forKey: PanelContentFont.storageKey))
                == .geist)
        defaults.set(PanelContentFont.system.rawValue, forKey: PanelContentFont.storageKey)
        #expect(
            PanelContentFont.resolved(defaults.string(forKey: PanelContentFont.storageKey))
                == .system)
    }

    #if canImport(AppKit)
        @Test(
            "Panel text styles floor macOS system sizes at 11 pt for readability",
            arguments: [
                (PanelTextStyle.title2, NSFont.TextStyle.title2), (.title3, .title3),
                (.headline, .headline), (.body, .body), (.callout, .callout),
                (.subheadline, .subheadline), (.footnote, .footnote), (.caption, .caption1),
                (.caption2, .caption2)
            ])
        func textStyleBases(style: PanelTextStyle, system: NSFont.TextStyle) {
            let expected = max(
                PanelTextStyle.minimumBaseSize,
                NSFont.preferredFont(forTextStyle: system).pointSize)
            #expect(style.baseSize == expected)
            #expect(style.baseSize >= 11)
        }
    #endif

    @Test("Panel text styles keep their hierarchy and weights")
    func textStyleHierarchy() {
        #expect(PanelTextStyle.headline.defaultWeight == .semibold)
        #expect(PanelTextStyle.body.defaultWeight == .regular)
        #expect(PanelTextStyle.caption.baseSize < PanelTextStyle.callout.baseSize)
        #expect(PanelTextStyle.callout.baseSize < PanelTextStyle.body.baseSize)
        #expect(PanelTextStyle.body.baseSize < PanelTextStyle.title3.baseSize)
        #expect(PanelTextStyle.title3.baseSize < PanelTextStyle.title2.baseSize)
    }

    @Test("A remembered size shows its preset; a manual size shows none")
    func presetMatching() {
        for preset in PanelSizePreset.allCases {
            #expect(PanelSizePreset.matching(preset.contentSize) == preset)
        }
        #expect(PanelSizePreset.matching(CGSize(width: 864.5, height: 540)) == .standard)
        #expect(PanelSizePreset.matching(CGSize(width: 900, height: 600)) == nil)
    }

    @Test("The panel is solid until the user opts into translucency")
    func translucencyDefaultsOff() throws {
        let suite = "panel-translucency-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(!PanelTranslucency.isEnabled(in: defaults))
        #expect(!PanelTranslucency.isEffective(in: defaults))
        defaults.set(true, forKey: PanelTranslucency.storageKey)
        #expect(PanelTranslucency.isEnabled(in: defaults))
        if #available(macOS 26.0, iOS 26.0, *) {
            #expect(PanelTranslucency.isEffective(in: defaults))
        } else {
            #expect(!PanelTranslucency.isEffective(in: defaults))
        }
        #expect(!PanelTranslucency.isEffective(enabled: false))
        #expect(
            PanelTranslucency.isEffective(enabled: true)
                == PanelTranslucency.isEffective(in: defaults))
    }

    @Test("Panel presets grow monotonically from Compact to Large")
    func panelPresetOrdering() {
        let compact = PanelSizePreset.compact.contentSize
        let standard = PanelSizePreset.standard.contentSize
        let large = PanelSizePreset.large.contentSize

        #expect(compact.width < standard.width)
        #expect(standard.width < large.width)
        #expect(compact.height < standard.height)
        #expect(standard.height < large.height)
        #expect(compact == CGSize(width: 760, height: 480))
    }

    @Test("List density resolves unknown or missing values to Standard and toggles")
    func listDensityResolution() {
        #expect(PanelListDensity.resolved(nil) == .standard)
        #expect(PanelListDensity.resolved("dense") == .standard)
        #expect(PanelListDensity.resolved("standard") == .standard)
        #expect(PanelListDensity.resolved("compact") == .compact)
        #expect(PanelListDensity.standard.toggled == .compact)
        #expect(PanelListDensity.compact.toggled == .standard)
    }

    @Test("List density persists under its UserDefaults storage key")
    func listDensityPersistence() throws {
        let suite = "panel-list-density-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(PanelListDensity.storageKey == "panel-list-density")
        #expect(
            PanelListDensity.resolved(defaults.string(forKey: PanelListDensity.storageKey))
                == .standard)
        defaults.set(PanelListDensity.compact.rawValue, forKey: PanelListDensity.storageKey)
        #expect(
            PanelListDensity.resolved(defaults.string(forKey: PanelListDensity.storageKey))
                == .compact)
    }

    @Test("Move pasted to top defaults off and resolves boolean export values")
    func movePastedToTopResolutionAndPersistence() throws {
        let suite = "panel-move-pasted-to-top-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(PanelPasteBehavior.storageKey == "panel-move-pasted-to-top")
        #expect(!PanelPasteBehavior.isEnabled(in: defaults))
        defaults.set(true, forKey: PanelPasteBehavior.storageKey)
        #expect(PanelPasteBehavior.isEnabled(in: defaults))
        #expect(PanelPasteBehavior.resolved("true") == true)
        #expect(PanelPasteBehavior.resolved("TRUE") == true)
        #expect(PanelPasteBehavior.resolved("false") == false)
        #expect(PanelPasteBehavior.resolved("maybe") == nil)
        #expect(PanelPasteBehavior.resolved(nil) == nil)
    }
}
