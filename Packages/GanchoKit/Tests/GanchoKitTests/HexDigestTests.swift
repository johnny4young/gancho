import Foundation
import Testing

@testable import GanchoKit

/// Stored hashes depend on these exact bytes; the vectors come from `shasum` and `openssl`.
@Suite("Hex digests")
struct HexDigestTests {
    private let abc = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

    @Test("Every byte encodes as two lowercase hex digits")
    func everyByte() {
        let bytes = [UInt8](UInt8.min...UInt8.max)
        #expect(bytes.lowercasedHex == bytes.map { String(format: "%02x", $0) }.joined())
        #expect([UInt8]().lowercasedHex.isEmpty)
    }

    @Test("SHA-256 callers keep their fixed vectors")
    func sha256Vectors() throws {
        let data = Data("abc".utf8)
        #expect(ContentDigest.sha256Hex(of: data) == abc)
        #expect(GanchoArchive.sha256(data) == abc)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("hex-digest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try data.write(to: file)
        #expect(try GanchoArchive.fileDigest(file) == abc)
    }

    @Test("The stored clip dedupe hash keeps its fixed vector")
    func clipHash() {
        #expect(
            ClipItem.hash(of: "abc", kind: .text)
                == "43a5ff255fbac5f34fb5bdea78101b43101390fb0d65c1d4927550d400bfab24")
    }

    @Test("The stored secret-exception HMAC keeps its fixed vector")
    func exceptionHash() throws {
        let key = try #require(SecretExceptionKey(bytes: Data(repeating: 0x0B, count: 32)))
        let policy = SecretDetectionPolicy(exceptionKey: key)
        #expect(
            policy.exceptionHash(of: "synthetic-value")
                == "f32e798d789984a66d64082bdaa323c5de8a99554259759f2a75e1cff5efff96")
    }
}
