#if os(macOS)
    import AppKit
    import GanchoAppCore
    import Testing

    @Suite("Quick Paste panel configuration")
    struct QuickPastePanelConfigurationTests {
        @Test("Production keeps the target app active and dismisses on focus loss")
        func productionIsNonactivatingAndHidesOnResignKey() {
            let configuration = QuickPastePanelConfiguration.resolved(isUITestLaunch: false)

            #expect(configuration == .production)
            #expect(configuration.styleMask.contains(.nonactivatingPanel))
            #expect(configuration.hidesOnResignKey)
            #expect(!configuration.hidesOnDeactivate)
            #expect(configuration.level == .floating)
            #expect(configuration.collectionBehavior.contains(.moveToActiveSpace))
            #expect(configuration.collectionBehavior.contains(.fullScreenAuxiliary))
        }

        @Test("UI-test launches stay activating and sticky so the runner can reach the panel")
        func uiTestLaunchIsActivatingAndSticky() {
            let configuration = QuickPastePanelConfiguration.resolved(isUITestLaunch: true)

            #expect(configuration == .uiTest)
            #expect(!configuration.styleMask.contains(.nonactivatingPanel))
            #expect(!configuration.hidesOnResignKey)
        }

        @Test("The two variants differ only in activation and focus-loss behavior")
        func variantsShareWindowChrome() {
            let production = QuickPastePanelConfiguration.production
            let uiTest = QuickPastePanelConfiguration.uiTest

            #expect(production.level == uiTest.level)
            #expect(production.collectionBehavior == uiTest.collectionBehavior)
            #expect(production.hidesOnDeactivate == uiTest.hidesOnDeactivate)
            #expect(production.styleMask.contains(.fullSizeContentView))
            #expect(production.styleMask.contains(.titled))
        }
    }
#endif
