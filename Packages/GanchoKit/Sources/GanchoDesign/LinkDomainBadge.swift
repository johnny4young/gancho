import Darwin
import Foundation

/// Privacy-first, 100% offline visual marker for URL clip tiles.
/// Derives a neutral single-letter uppercase monogram from `ClipLinkParts.host`
/// (never making network requests), falling back to outline SF Symbols for
/// `localhost`, IP literals, invalid hosts, and masked clips.
public enum LinkDomainBadge: Equatable, Sendable {
    case monogram(String)
    case symbol(String)

    nonisolated public static func resolve(preview: String, masked: Bool) -> Self {
        guard !masked, let parts = ClipLinkParts(text: preview) else {
            return .symbol("link")
        }
        let host = parts.host
        let lower = host.lowercased()
        if lower == "localhost" || lower.hasSuffix(".localhost") || isIPAddress(lower) {
            return .symbol("network")
        }
        guard let first = host.first, first.isLetter || first.isNumber else {
            return .symbol("link")
        }
        return .monogram(String(first).uppercased())
    }

    nonisolated private static func isIPAddress(_ host: String) -> Bool {
        var candidate = host
        if candidate.hasPrefix("["), candidate.hasSuffix("]") {
            candidate = String(candidate.dropFirst().dropLast())
        }
        if let zoneIndex = candidate.firstIndex(of: "%") {
            candidate = String(candidate[..<zoneIndex])
        }
        guard !candidate.isEmpty else { return false }

        var ipv4 = in_addr()
        if candidate.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            return true
        }
        var ipv6 = in6_addr()
        if candidate.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 {
            return true
        }
        return false
    }
}
