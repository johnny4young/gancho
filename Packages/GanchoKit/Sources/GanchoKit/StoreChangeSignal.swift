import Foundation

#if canImport(Darwin)
    import Darwin
    import notify
#endif

/// Content-free inter-process Darwin notification emitted after external store
/// writes (CLI or MCP) so the running app refreshes Library, Panel, and
/// Spotlight without carrying any clip data in the signal.
public enum StoreChangeSignal {
    public static let notificationName = "com.johnny4young.gancho.store-changed"

    #if os(macOS)
        public static func post(name: String = notificationName) {
            _ = notify_post(name)
        }

        /// Retains a `notify_register_dispatch` token and cancels it on deinit.
        public final class Observer: @unchecked Sendable {
            private let lock = NSLock()
            private var token: Int32 = NOTIFY_TOKEN_INVALID

            public init?(
                name: String = StoreChangeSignal.notificationName,
                queue: DispatchQueue = .main,
                handler: @escaping @Sendable () -> Void
            ) {
                var registered: Int32 = NOTIFY_TOKEN_INVALID
                let status = notify_register_dispatch(name, &registered, queue) { _ in
                    handler()
                }
                guard status == NOTIFY_STATUS_OK else { return nil }
                token = registered
            }

            public func cancel() {
                let toCancel = lock.withLock { () -> Int32 in
                    let current = token
                    token = NOTIFY_TOKEN_INVALID
                    return current
                }
                if toCancel != NOTIFY_TOKEN_INVALID {
                    notify_cancel(toCancel)
                }
            }

            deinit {
                cancel()
            }
        }
    #endif
}
