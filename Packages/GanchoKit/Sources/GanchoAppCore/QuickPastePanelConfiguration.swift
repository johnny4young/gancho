#if os(macOS)
    import AppKit

    /// Window behavior of the Quick Paste panel. Production keeps the target app
    /// active (nonactivating key panel) and dismisses on focus loss so paste-back
    /// lands in that app; UI-test launches use an activating, sticky panel the
    /// XCUITest runner can reach.
    public struct QuickPastePanelConfiguration: Equatable {
        public let styleMask: NSWindow.StyleMask
        public let hidesOnResignKey: Bool
        public let hidesOnDeactivate: Bool
        public let level: NSWindow.Level
        public let collectionBehavior: NSWindow.CollectionBehavior

        public static var production: QuickPastePanelConfiguration {
            QuickPastePanelConfiguration(
                styleMask: [.titled, .nonactivatingPanel, .fullSizeContentView],
                hidesOnResignKey: true,
                hidesOnDeactivate: false,
                level: .floating,
                collectionBehavior: [.moveToActiveSpace, .fullScreenAuxiliary])
        }

        public static var uiTest: QuickPastePanelConfiguration {
            QuickPastePanelConfiguration(
                styleMask: [.titled, .closable, .fullSizeContentView],
                hidesOnResignKey: false,
                hidesOnDeactivate: false,
                level: .floating,
                collectionBehavior: [.moveToActiveSpace, .fullScreenAuxiliary])
        }

        public static func resolved(isUITestLaunch: Bool) -> QuickPastePanelConfiguration {
            isUITestLaunch ? .uiTest : .production
        }
    }
#endif
