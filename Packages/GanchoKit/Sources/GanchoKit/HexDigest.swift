import CryptoKit
import Foundation

extension Sequence where Element == UInt8 {
    /// Encodes bytes as lowercase hexadecimal without per-byte `String(format:)` overhead.
    public var lowercasedHex: String {
        let hex: StaticString = "0123456789abcdef"
        return hex.withUTF8Buffer { table in
            var output: [UInt8] = []
            output.reserveCapacity(underestimatedCount * 2)
            for byte in self {
                output.append(table[Int(byte >> 4)])
                output.append(table[Int(byte & 0x0F)])
            }
            return String(bytes: output, encoding: .utf8) ?? ""
        }
    }
}

/// Shared cryptographic hex-digest helpers across Gancho modules.
public enum ContentDigest {
    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).lowercasedHex
    }
}
