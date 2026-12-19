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
                "DetachedPeekWindowController.swift"
            ])
        #expect(offenders.isEmpty, "use bringToFront(): \(offenders)")

        let detachedURL = LocalizationTests.repoRoot
            .appendingPathComponent("Apps/GanchoMac/DetachedPeekWindowController.swift")
        let detachedSource = try String(contentsOf: detachedURL, encoding: .utf8)
        #expect(detachedSource.contains(".nonactivatingPanel"))
    }
}
