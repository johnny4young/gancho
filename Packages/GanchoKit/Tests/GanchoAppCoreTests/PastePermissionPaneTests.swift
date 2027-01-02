import Foundation
import Testing

@testable import GanchoAppCore

@Suite("Paste permission pane")
struct PastePermissionPaneTests {
    @Test(
        "Each macOS version maps to the entry System Settings shows",
        arguments: [
            (15, 4, PastePermissionPane.accessibility),
            (26, 6, .accessibility),
            (27, 0, .deviceControlAndDataAccess),
            (27, 2, .deviceControlAndDataAccess),
            (27, 3, .systemAndAppProtectionOverride),
            (28, 0, .systemAndAppProtectionOverride)
        ])
    func mapping(major: Int, minor: Int, expected: PastePermissionPane) {
        let version = OperatingSystemVersion(
            majorVersion: major, minorVersion: minor, patchVersion: 0)
        #expect(PastePermissionPane(version) == expected)
    }
}
