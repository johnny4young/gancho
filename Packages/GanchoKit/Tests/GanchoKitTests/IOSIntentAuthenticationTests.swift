import Foundation
import Testing

@Suite("iOS intent authentication")
struct IOSIntentAuthenticationTests {
    /// Intents that neither return nor change a saved clip, plus the panic wipe.
    private static let runsWhileLocked: Set<String> = [
        "ClearSensitiveIntent", "SaveClipboardIntent", "ShowWidgetBoardIntent"
    ]

    @Test("Every iOS intent and entity asks to unlock unless it is listed as safe while locked")
    func contentRequiresUnlock() throws {
        var unprotected: Set<String> = []
        for folder in ["Apps/GanchoiOS", "Apps/GanchoShared", "Apps/GanchoWidgets"] {
            let root = LocalizationTests.repoRoot.appendingPathComponent(folder)
            let files = try #require(
                FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            for case let url as URL in files where url.pathExtension == "swift" {
                let source = try String(contentsOf: url, encoding: .utf8)
                for type in source.components(separatedBy: "\nstruct ").dropFirst() {
                    guard let header = type.split(separator: "{").first,
                        header.contains(/: (\w+, )*\w*(Intent|AppEntity)\b/)
                    else { continue }
                    let body = type.components(separatedBy: "\n}").first ?? type
                    if !body.contains("= .requiresLocalDeviceAuthentication") {
                        unprotected.insert(String(header.prefix { $0 != ":" }))
                    }
                }
            }
        }
        #expect(unprotected == Self.runsWhileLocked)
    }
}
