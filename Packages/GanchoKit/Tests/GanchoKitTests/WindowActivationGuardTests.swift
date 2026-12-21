import Foundation
import Testing

/// A menu-bar agent's `NSApp.activate()` can be refused, which leaves a window
/// behind the active app, so Mac windows open through `bringToFront()`.
@Suite("Mac windows open above the active app")
struct WindowActivationGuardTests {
    /// Nonactivating floating panels keep the target app active so they can paste into it.
    @Test func windowsOpenThroughBringToFront() throws {
        let offenders = try DesignTokenGuardTests.matches(
            of: #"makeKeyAndOrderFront\("#,
            excluding: [
                "NSWindow+BringToFront.swift", "PanelController.swift",
                "DetachedPeekWindowController.swift", "QuickPasteController.swift"
            ])
        #expect(offenders.isEmpty, "use bringToFront(): \(offenders)")

        let macApp = LocalizationTests.repoRoot.appendingPathComponent("Apps/GanchoMac")
        let peek = try String(
            contentsOf: macApp.appendingPathComponent("DetachedPeekWindowController.swift"),
            encoding: .utf8)
        #expect(peek.contains(".nonactivatingPanel"), "peek window must stay nonactivating")

        // Quick Paste's mask lives in `QuickPastePanelConfiguration` (tested in
        // GanchoAppCoreTests); the controller must keep applying it.
        let quickPaste = try String(
            contentsOf: macApp.appendingPathComponent("QuickPasteController.swift"),
            encoding: .utf8)
        for applied in [
            "styleMask: configuration.styleMask", "panelConfiguration.hidesOnResignKey",
            "created.level = configuration.level"
        ] {
            #expect(
                quickPaste.contains(applied), "Quick Paste must apply its configuration: \(applied)"
            )
        }
    }
}
