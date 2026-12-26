import Foundation

#if canImport(AppKit)
    import AppKit
#endif

/// Resolves a captured clip's `sourceAppBundleID` to a human label (and icon)
/// for the history's "From …" insight. The live name/icon come from
/// `NSWorkspace`; the pure `fallbackName` — used when the app is not installed
/// or resolvable, and in tests — derives a readable name from the bundle id.
public enum SourceApp {
    /// A readable name derived purely from a bundle id. Known platform aliases
    /// use their familiar product name; otherwise the last dot-separated
    /// segment is capitalized (the one before it when the last only names a
    /// platform, as in `com.figma.Desktop`), or the whole id when it has no dots.
    public static func fallbackName(forBundleID bundleID: String) -> String {
        if bundleID == "com.apple.mobilesafari" { return "Safari" }
        let segments = bundleID.split(separator: ".")
        var segment = segments.last.map(String.init) ?? bundleID
        if segments.count > 2, genericSegments.contains(segment.lowercased()) {
            segment = String(segments[segments.count - 2])
        }
        guard let first = segment.first else { return bundleID }
        return first.uppercased() + segment.dropFirst()
    }

    /// Last segments that name a platform or build, not the app.
    private static let genericSegments: Set<String> = ["desktop", "mac", "macos", "app", "ios"]

    #if canImport(AppKit)
        // Bounded caches prevent unbounded growth across weeks of menu-bar uptime
        // when synced or imported clips reference many bundle identifiers.
        private static let maxCachedApps = 128
        @MainActor private static var urlCache: [String: URL?] = [:]
        @MainActor private static var urlOrder: [String] = []
        @MainActor private static var nameCache: [String: String] = [:]
        @MainActor private static var nameOrder: [String] = []
        @MainActor private static var iconCache: [String: NSImage?] = [:]
        @MainActor private static var iconOrder: [String] = []

        @MainActor private static func appURL(forBundleID bundleID: String) -> URL? {
            if let cached = urlCache[bundleID] { return cached }
            let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
            store(url, forKey: bundleID, in: &urlCache, order: &urlOrder)
            return url
        }

        @MainActor private static func store<Value>(
            _ value: Value, forKey key: String,
            in cache: inout [String: Value], order: inout [String]
        ) {
            if cache[key] == nil {
                order.append(key)
                if order.count > maxCachedApps {
                    let evicted = order.removeFirst()
                    cache.removeValue(forKey: evicted)
                }
            }
            cache[key] = value
        }

        /// The installed app's Finder display name (cached), falling back to
        /// `fallbackName` when the bundle id can't be resolved to an app.
        @MainActor public static func displayName(forBundleID bundleID: String) -> String {
            if let cached = nameCache[bundleID] { return cached }
            var resolved = fallbackName(forBundleID: bundleID)
            if let url = appURL(forBundleID: bundleID) {
                var name = FileManager.default.displayName(atPath: url.path)
                if name.hasSuffix(".app") { name = String(name.dropLast(4)) }
                if !name.isEmpty { resolved = name }
            }
            store(resolved, forKey: bundleID, in: &nameCache, order: &nameOrder)
            return resolved
        }

        /// The installed app's icon (cached), or nil when unresolvable.
        @MainActor public static func icon(forBundleID bundleID: String) -> NSImage? {
            if let cached = iconCache[bundleID] { return cached }
            let icon = appURL(forBundleID: bundleID)
                .map { NSWorkspace.shared.icon(forFile: $0.path) }
            store(icon, forKey: bundleID, in: &iconCache, order: &iconOrder)
            return icon
        }
    #endif
}
