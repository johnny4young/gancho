import Foundation
import Testing

@testable import GanchoAppCore

@Suite("Paste permission copy — OS-versioned pane naming and copy keys")
struct PastePermissionCopyTests {
    @Test(
        "Maps macOS versions to the matching System Settings pane",
        arguments: [
            (15, 4, 0, PastePermissionPane.accessibility),
            (26, 2, 0, PastePermissionPane.accessibility),
            (27, 0, 0, PastePermissionPane.deviceControlAndDataAccess),
            (27, 2, 1, PastePermissionPane.deviceControlAndDataAccess),
            (27, 3, 0, PastePermissionPane.systemAndAppProtectionOverride),
            (27, 3, 1, PastePermissionPane.systemAndAppProtectionOverride),
            (28, 0, 0, PastePermissionPane.systemAndAppProtectionOverride)
        ])
    func paneMapping(
        major: Int, minor: Int, patch: Int, expected: PastePermissionPane
    ) {
        let version = OperatingSystemVersion(
            majorVersion: major, minorVersion: minor, patchVersion: patch)
        #expect(PastePermissionCopy.pane(for: version) == expected)
        #expect(PastePermissionPane.current(version: version) == expected)
    }

    @Test("Only macOS 27.3+ enables the override guidance callout")
    func overrideGuidanceFlag() {
        #expect(!PastePermissionPane.accessibility.showsOverrideGuidance)
        #expect(!PastePermissionPane.deviceControlAndDataAccess.showsOverrideGuidance)
        #expect(PastePermissionPane.systemAndAppProtectionOverride.showsOverrideGuidance)
    }

    @Test("Provides distinct non-empty keys without the inaccurate 'only permission' claim")
    func copyKeys() {
        let panes = PastePermissionPane.allCases
        let names = panes.map(PastePermissionCopy.paneName(for:))
        let bodies = panes.map(PastePermissionCopy.onboardingBodyKey(for:))
        let toasts = panes.map(PastePermissionCopy.copyOnlyToastKey(for:))

        #expect(Set(names).count == panes.count)
        #expect(Set(bodies).count == panes.count)
        #expect(Set(toasts).count == panes.count)

        for value in names + bodies + toasts {
            #expect(!value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(!value.lowercased().contains("the only permission"))
        }

        for pane in panes {
            let name = PastePermissionCopy.paneName(for: pane)
            #expect(PastePermissionCopy.onboardingBodyKey(for: pane).contains(name))
            #expect(PastePermissionCopy.copyOnlyToastKey(for: pane).contains(name))
        }
    }

    @Test("Parses valid version strings and rejects malformed values")
    func parseVersion() {
        let twoPart = PastePermissionCopy.parseVersion("27.3")
        #expect(twoPart?.majorVersion == 27)
        #expect(twoPart?.minorVersion == 3)
        #expect(twoPart?.patchVersion == 0)

        let threePart = PastePermissionCopy.parseVersion("27.3.1")
        #expect(threePart?.majorVersion == 27)
        #expect(threePart?.minorVersion == 3)
        #expect(threePart?.patchVersion == 1)

        #expect(PastePermissionCopy.parseVersion("") == nil)
        #expect(PastePermissionCopy.parseVersion("abc") == nil)
        #expect(PastePermissionCopy.parseVersion("27.-1") == nil)
        #expect(PastePermissionCopy.parseVersion("27.3.1.0") == nil)
    }
}
