import ClipboardCore
import Testing

@Suite("Capture ignore reasons — which skips protected a secret")
struct CaptureIgnoreReasonTests {
    @Test("Only the pasteboard privacy markers count as protected secrets")
    func onlySensitiveTypeProtectsSecrets() {
        let protecting = CaptureIgnoreReason.allCases.filter(\.protectsSecrets)
        #expect(protecting == [.sensitiveType])
    }

    @Test("Filter, size, denylist and user skips are not counted as secrets")
    func secretsProtectedIgnoresOtherReasons() {
        let counts: [CaptureIgnoreReason: Int] = [
            .sensitiveType: 3,
            .preferenceFiltered: 5,
            .oversizedPayload: 7,
            .denylistedApp: 11,
            .userIgnoredNext: 13
        ]
        #expect(CaptureIgnoreReason.secretsProtected(in: counts) == 3)
        #expect(CaptureIgnoreReason.secretsProtected(in: [:]) == 0)
    }
}
