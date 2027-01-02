import ClipboardCore
import Foundation
import GanchoKit

extension AppModel {
    /// `-seed-peek-multi-secret`: two distinct synthetic secret findings so UI
    /// tests can verify the scoped checklist sheet, partial allow, and final demotion.
    func seedPeekMultiSecretIfRequested() -> Task<Void, Never>? {
        #if DEBUG
            guard CommandLine.arguments.contains("-seed-peek-multi-secret"),
                CommandLine.arguments.contains("-use-temp-durable-store"), let fullStore
            else { return nil }
            return Task {
                let now = Date()
                let awsKey = "AKIA" + "IOSFODNN7EXAMPLE"
                let githubTok = "ghp_" + String(repeating: "A1b2", count: 9)
                let body = "aws=\(awsKey)\ngithub=\(githubTok)"
                let item = ClipItem(
                    createdAt: now.addingTimeInterval(-30), kind: .secret, preview: "●●●●",
                    contentHash: "peek-multi-secret",
                    sourceAppBundleID: "com.apple.Terminal",
                    isSensitive: true, expiresAt: now.addingTimeInterval(570))
                _ = try? await fullStore.insert(item, content: .text(body))
                await refreshRecents()
            }
        #else
            return nil
        #endif
    }
}
