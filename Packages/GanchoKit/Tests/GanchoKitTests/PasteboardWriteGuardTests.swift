import Testing

/// A view that writes the pasteboard itself skips secret detection, so its copy
/// could send a secret to other devices.
@Suite("Mac copies conceal secrets")
struct PasteboardWriteGuardTests {
    @Test("Only an edited image and Gancho's own commands skip the copier")
    func copiesGoThroughTheCopier() throws {
        let offenders = try DesignTokenGuardTests.matches(
            of:
                #"SystemPasteboardWriter\(\)\s*\.|NSPasteboard\.general\s*\.(set|write|clear|prepare)"#,
            excluding: [
                "AppModel+NotchShelf.swift", "MCPAccessView.swift", "NewMCPGrantView.swift"
            ])
        #expect(offenders.isEmpty, "use AppModel.copier: \(offenders)")
    }
}
