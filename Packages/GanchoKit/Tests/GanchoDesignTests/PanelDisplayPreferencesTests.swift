import CoreGraphics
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
        #expect(PanelTextSize.resolved("large") == .large)
    }

    @Test("Text size is a scale around the standard styles")
    func textScaleOrdering() {
        #expect(PanelTextSize.small.scale < 1)
        #expect(PanelTextSize.standard.scale == 1)
        #expect(PanelTextSize.large.scale > 1)
    }

    #if canImport(AppKit)
        @Test(
            "Panel text styles start from the system's own sizes",
            arguments: [
                (PanelTextStyle.title2, NSFont.TextStyle.title2), (.title3, .title3),
                (.headline, .headline), (.body, .body), (.callout, .callout),
                (.subheadline, .subheadline), (.footnote, .footnote), (.caption, .caption1),
                (.caption2, .caption2)
            ])
        func textStyleBases(style: PanelTextStyle, system: NSFont.TextStyle) {
            #expect(style.baseSize == NSFont.preferredFont(forTextStyle: system).pointSize)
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
        defaults.set(true, forKey: PanelTranslucency.storageKey)
        #expect(PanelTranslucency.isEnabled(in: defaults))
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

    @Test("Compact density doubles visible capacity into the 25–30 clip target range")
    func listDensityMetrics() {
        #expect(PanelListDensity.compact.rowHeight < PanelListDensity.standard.rowHeight)
        #expect(PanelListDensity.compact.rowPitch() < PanelListDensity.standard.rowPitch())
        let largeViewport = PanelSizePreset.large.contentSize.height - 155
        let standardViewport = PanelSizePreset.standard.contentSize.height - 155
        let compactInLarge = PanelListDensity.visibleRowCapacity(
            viewportHeight: largeViewport, density: .compact)
        let compactInStandard = PanelListDensity.visibleRowCapacity(
            viewportHeight: standardViewport, density: .compact)
        let standardInLarge = PanelListDensity.visibleRowCapacity(
            viewportHeight: largeViewport, density: .standard)
        #expect((25...30).contains(compactInLarge), "compact in large: \(compactInLarge)")
        #expect(compactInStandard >= 20, "compact in standard: \(compactInStandard)")
        #expect(compactInLarge >= standardInLarge * 2)
    }

    @Test("Visible row capacity returns zero for non-positive or non-finite inputs")
    func listDensityCapacityGuards() {
        #expect(PanelListDensity.visibleRowCapacity(viewportHeight: 0, density: .compact) == 0)
        #expect(PanelListDensity.visibleRowCapacity(viewportHeight: -100, density: .compact) == 0)
        #expect(
            PanelListDensity.visibleRowCapacity(viewportHeight: .infinity, density: .compact) == 0)
        #expect(PanelListDensity.visibleRowCapacity(viewportHeight: .nan, density: .compact) == 0)
        #expect(
            PanelListDensity.visibleRowCapacity(viewportHeight: 500, density: .compact, scale: 0)
                == 0)
        #expect(
            PanelListDensity.visibleRowCapacity(viewportHeight: 500, density: .compact, scale: -1)
                == 0)
        #expect(
            PanelListDensity.visibleRowCapacity(
                viewportHeight: 500, density: .compact, scale: .infinity) == 0)
    }
}
