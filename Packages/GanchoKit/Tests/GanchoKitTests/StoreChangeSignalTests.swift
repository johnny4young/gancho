import Foundation
import Testing

@testable import GanchoKit

@Suite("StoreChangeSignal and SQLite data_version cross-process detection")
struct StoreChangeSignalTests {
    #if os(macOS)
        @Test("Darwin notification delivers content-free signal across observer")
        func darwinSignalDelivers() async throws {
            let scopedName = "com.johnny4young.gancho.test.store-changed.\(UUID().uuidString)"
            let queue = DispatchQueue(label: "com.johnny4young.gancho.test.store-change")
            let received = SignalCounter()
            let observer = try #require(
                StoreChangeSignal.Observer(name: scopedName, queue: queue) {
                    received.increment()
                })
            defer { observer.cancel() }

            StoreChangeSignal.post(name: scopedName)
            for _ in 0..<40 where received.value == 0 {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(received.value >= 1)
        }
    #endif

    @Test("GRDBClipboardStore.dataVersion advances on external process writes only")
    func dataVersionDetectsExternalWrites() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-version-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let appStore = try GRDBClipboardStore(directory: dir, passphrase: nil)
        let externalStore = try GRDBClipboardStore(directory: dir, passphrase: nil)

        let baseline = try await appStore.dataVersion()
        let item = ClipItem(kind: .text, preview: "local", contentHash: "h1")
        _ = try await appStore.insert(item, content: .text("local"))
        let afterLocalWrite = try await appStore.dataVersion()
        #expect(afterLocalWrite == baseline, "in-process writer commits do not bump data_version")

        try await externalStore.setPinned(id: item.id, true)
        let afterExternalWrite = try await appStore.dataVersion()
        #expect(
            afterExternalWrite != baseline,
            "external connection commits must bump PRAGMA data_version")
    }
}

private final class SignalCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
