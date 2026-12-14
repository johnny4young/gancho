import Foundation

/// Tells the app that the `gancho` command changed a clip. Like
/// `MCPAccessSignal`, it carries only its name, so a forged post can only make
/// the app reload what is already in the store.
public enum StoreChangeSignal {
    public static let name = Notification.Name("com.johnny4young.gancho.store-changed")

    #if os(macOS)
        public static func post(to center: DistributedNotificationCenter = .default()) {
            center.postNotificationName(name, object: nil, userInfo: nil, deliverImmediately: true)
        }
    #endif
}
