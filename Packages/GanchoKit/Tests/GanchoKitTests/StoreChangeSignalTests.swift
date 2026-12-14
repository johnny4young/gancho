#if os(macOS)
    import Foundation
    import Testing

    @testable import GanchoKit

    @Suite("Store change signal")
    struct StoreChangeSignalTests {
        @Test("The signal carries its name and nothing else")
        func postsNameOnly() {
            let center = RecordingCenter()
            StoreChangeSignal.post(to: center)
            #expect(center.posts.count == 1)
            #expect(center.posts.first?.name == StoreChangeSignal.name)
            #expect(center.posts.first?.hasPayload == false)
        }
    }

    private final class RecordingCenter: DistributedNotificationCenter, @unchecked Sendable {
        private(set) var posts: [(name: Notification.Name, hasPayload: Bool)] = []

        override func postNotificationName(
            _ name: Notification.Name, object: String?, userInfo: [AnyHashable: Any]?,
            deliverImmediately: Bool
        ) {
            posts.append((name, object != nil || userInfo != nil))
        }
    }
#endif
