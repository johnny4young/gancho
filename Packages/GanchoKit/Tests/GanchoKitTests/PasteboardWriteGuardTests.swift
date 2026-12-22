import Testing

/// A view that writes the pasteboard itself skips secret detection, so its copy
/// could send a secret to other devices. Copies go through `AppModel`.
@Suite("Mac copies conceal secrets")
struct PasteboardWriteGuardTests {
    @Test func copiesGoThroughAppModel() throws {
        let offenders = try DesignTokenGuardTests.matches(
            of: #"SystemPasteboardWriter\(|NSPasteboard\.general\.(set|write|clear|prepare)"#,
            excluding: ["AppModel.swift"])
        #expect(offenders.isEmpty, "use AppModel.writeToPasteboard: \(offenders)")
    }
}
