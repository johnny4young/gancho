import Foundation
import Testing

@Suite("iOS AppIntent authentication policy")
struct IOSIntentAuthenticationTests {
    private static func source(_ relativePath: String) throws -> String {
        try String(
            contentsOf: LocalizationTests.repoRoot.appendingPathComponent(relativePath),
            encoding: .utf8)
    }

    @Test("Every iOS intent that returns or modifies clip content requires device authentication")
    func contentIntentsRequireLocalAuthentication() throws {
        let checks: [(file: String, declaration: String)] = [
            ("Apps/GanchoiOS/CaptureIntents.swift", "struct SearchClipIntent: AppIntent"),
            ("Apps/GanchoiOS/CaptureIntents.swift", "struct CopyLastURLIntent: AppIntent"),
            ("Apps/GanchoiOS/CaptureIntents.swift", "struct AskClipboardIntent: AppIntent"),
            ("Apps/GanchoiOS/PinClipIntent.swift", "struct PinClipIntent: AppIntent"),
            (
                "Apps/GanchoShared/WidgetState.swift",
                "struct CopyClipAgainIntent: LiveActivityIntent"
            )
        ]

        for (file, marker) in checks {
            let text = try Self.source(file)
            let start = try #require(
                text.range(of: marker), "Missing \(marker) in \(file)")
            let afterStart = text[start.lowerBound...]
            // Inspect up to the next top-level struct/enum declaration or EOF.
            let nextDecl =
                afterStart.dropFirst(marker.count).range(of: "\nstruct ")
                ?? afterStart.dropFirst(marker.count).range(of: "\nenum ")
            let body = nextDecl.map { String(afterStart[..<$0.lowerBound]) } ?? String(afterStart)
            #expect(
                body.contains(
                    "authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication"
                ),
                "\(marker) in \(file) must require local device authentication")
        }
    }
}
