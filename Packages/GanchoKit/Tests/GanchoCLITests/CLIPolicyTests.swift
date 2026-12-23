import ClipboardCore
import Foundation
import GanchoKit
import Testing

@testable import gancho

@Suite("gancho CLI — privacy decisions")
struct CLIPolicyTests {
    @Test("save refuses detected secrets and bare JWTs unless --allow-secret is given")
    func saveRefusesSecrets() {
        // Split so the synthetic fixture is not a contiguous credential in source.
        let secret = "db pass" + "word: hunter2-is-bad"
        let refusal = CLIPolicy.saveRefusal(for: secret, allowSecret: false)
        #expect(refusal != nil)
        #expect(refusal?.contains("hunter2") == false, "the refusal must stay content-free")
        #expect(CLIPolicy.saveRefusal(for: secret, allowSecret: true) == nil)
        #expect(CLIPolicy.saveRefusal(for: "func greet() {}", allowSecret: false) == nil)

        let jwt =
            "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9."
            + "eyJzdWIiOiIxMjM0NTY3ODkwIn0."
            + "dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U"
        let jwtRefusal = CLIPolicy.saveRefusal(for: jwt, allowSecret: false)
        #expect(jwtRefusal?.contains("jwt") == true)
        #expect(jwtRefusal?.contains("eyJ") == false, "the refusal must stay content-free")
        #expect(CLIPolicy.saveRefusal(for: jwt, allowSecret: true) == nil)
    }

    @Test("copy refuses sensitive clips unless --reveal and leaves expiry to the store")
    func copyRefusals() {
        let now = Date(timeIntervalSince1970: 1_000)
        let plain = ClipItem(preview: "plain", contentHash: "p")
        let sensitive = ClipItem(
            kind: .secret, preview: "••••", contentHash: "s", isSensitive: true,
            expiresAt: now.addingTimeInterval(60))
        // Retention keeps a pinned, non-sensitive clip past its expiry date.
        let keptPastExpiry = ClipItem(
            preview: "kept", contentHash: "k", isPinned: true,
            expiresAt: now.addingTimeInterval(-1))

        #expect(CLIPolicy.copyRefusal(for: plain, reveal: false) == nil)
        #expect(CLIPolicy.copyRefusal(for: sensitive, reveal: false) != nil)
        #expect(CLIPolicy.copyRefusal(for: sensitive, reveal: true) == nil)
        #expect(CLIPolicy.copyRefusal(for: keptPastExpiry, reveal: false) == nil)
    }

    @Test("searchQuery excludes sensitive and masked kinds by default unless opted in")
    func searchQueryExcludesSensitiveByDefault() {
        let safe = CLIPolicy.searchQuery(text: "tok", mode: .fuzzy, includeSensitive: false)
        #expect(safe.excludesSensitive)
        #expect(safe.kinds == ClipContentKind.unmaskedKinds)
        #expect(safe.kinds?.contains(.secret) == false)
        #expect(safe.kinds?.contains(.jwt) == false)

        let inclusive = CLIPolicy.searchQuery(text: "tok", mode: .regex, includeSensitive: true)
        #expect(!inclusive.excludesSensitive)
        #expect(inclusive.kinds == nil)
    }

    @Test("pin refuses both sensitive and masked-kind clips")
    func pinRefusesSensitiveAndMaskedClips() {
        let plain = ClipItem(preview: "ok", contentHash: "p")
        let sensitive = ClipItem(kind: .text, preview: "•••", contentHash: "s", isSensitive: true)
        let jwt = ClipItem(kind: .jwt, preview: "•••", contentHash: "j", isSensitive: false)

        #expect(CLIPolicy.pinRefusal(for: plain, pinned: true) == nil)
        #expect(CLIPolicy.pinRefusal(for: sensitive, pinned: true) != nil)
        #expect(CLIPolicy.pinRefusal(for: jwt, pinned: true) != nil)
        #expect(CLIPolicy.pinRefusal(for: jwt, pinned: false) != nil)
    }

    @Test("copy keeps masked clips concealed and on this Mac, and honors --local-only")
    func copyWritePolicy() {
        let plain = ClipItem(preview: "plain", contentHash: "p")
        let sensitive = ClipItem(kind: .secret, contentHash: "s", isSensitive: true)
        let jwt = ClipItem(kind: .jwt, contentHash: "j", isSensitive: false)

        let text = ClipContent.text("plain words about lunch")
        #expect(!CLIPolicy.copyWritePolicy(for: plain, content: text, localOnly: false).localOnly)
        #expect(
            CLIPolicy.copyWritePolicy(for: plain, content: text, localOnly: true)
                == PasteboardWritePolicy(localOnly: true))
        for masked in [sensitive, jwt] {
            #expect(
                CLIPolicy.copyWritePolicy(for: masked, content: text, localOnly: false)
                    == PasteboardWritePolicy(concealed: true, localOnly: true, transient: true))
        }
    }

    @Test("copy conceals a secret snippet saved with --allow-secret, which carries no flag")
    func copyConcealsUnflaggedSecret() {
        let snippet = ClipItem(kind: .code, preview: "db", contentHash: "c")
        // Split so the synthetic fixture is not a contiguous credential in source.
        let secret = ClipContent.text("db pass" + "word: hunter2-is-bad")

        #expect(CLIPolicy.copyRefusal(for: snippet, reveal: false) == nil)
        #expect(
            CLIPolicy.copyWritePolicy(for: snippet, content: secret, localOnly: false)
                == .explicitCopy(concealed: true))
    }

    @Test("copy conceals a merged clip when one standalone part is a secret")
    func copyConcealsMergedSecretPart() {
        let jwt =
            "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9."
            + "eyJzdWIiOiIxMjM0NTY3ODkwIn0."
            + "dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U"
        let merged = ClipItem(
            kind: .text, preview: "note", contentHash: "m",
            parts: ClipParts(separator: .newline, lengths: ["note".count, jwt.count]))
        let content = ClipContent.text("note\n" + jwt)

        #expect(
            CLIPolicy.copyWritePolicy(for: merged, content: content, localOnly: false)
                == .explicitCopy(concealed: true))
    }

    @Test("copy says when it kept a clip on this Mac without being asked")
    func copyNotesConcealment() {
        let clip = ClipItem(preview: "clip", contentHash: "n")
        let secret = ClipContent.text("db pass" + "word: hunter2-is-bad")
        func note(_ content: ClipContent, localOnly: Bool) -> String? {
            CLIPolicy.copyNote(
                for: CLIPolicy.copyWritePolicy(for: clip, content: content, localOnly: localOnly))
        }

        #expect(note(secret, localOnly: false)?.contains("this Mac only") == true)
        #expect(note(.text("lunch at noon"), localOnly: false) == nil)
        #expect(note(.text("lunch at noon"), localOnly: true) == nil)
    }

    @Test(
        "copy refuses arguments it does not know, so a mistyped --local-only never copies",
        arguments: [
            ["ID", "--localonly"], ["ID", "--local"], ["ID", "--local-only=true"],
            ["--localonly", "ID"], ["ID", "--local-only", "true"]
        ])
    func copyRefusesUnknownArguments(arguments: [String]) {
        #expect(CLIPolicy.copyProblem(in: CLIOptions(arguments)) != nil)
    }

    @Test(
        "copy accepts its id with or without its switches",
        arguments: [["ID"], ["ID", "--local-only"], ["--local-only", "--reveal", "ID"]])
    func copyAcceptsKnownArguments(arguments: [String]) {
        #expect(CLIPolicy.copyProblem(in: CLIOptions(arguments)) == nil)
    }

    @Test("copy keeps multi-file references as newline-separated text for CLI pipelines")
    func copyFileReferencesPreserveNewlineText() {
        let mapped = CLIPolicy.copyContent(for: .fileReferences(["/tmp/a.txt", "/tmp/b.txt"]))
        #expect(mapped == .text("/tmp/a.txt\n/tmp/b.txt"))
        #expect(CLIPolicy.copyContent(for: .text("hi")) == .text("hi"))
    }

    @Test("export --out writes an owner-only file, also over an existing one")
    func exportIsOwnerOnly() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-export-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("old".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)

        try CLIPolicy.writePrivately(Data("{}".utf8), to: url)

        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try Data(contentsOf: url) == Data("{}".utf8))
    }

    @Test("A write tells the app only after it succeeds")
    func signalsOnlyAfterSuccess() async throws {
        var log: [String] = []
        let value = try await signalledWrite(
            signal: { log.append("signal") },
            {
                log.append("write")
                return 7
            })
        #expect(value == 7)
        #expect(log == ["write", "signal"])

        await #expect(throws: CancellationError.self) {
            try await signalledWrite(
                signal: { log.append("signal") }, { throw CancellationError() })
        }
        #expect(log == ["write", "signal"])
    }

    @Test("CLI surfaces actionable message on keyUnreachable and opens store as auxiliary")
    func cliOpensStoreFailClosed() throws {
        let dir = URL(fileURLWithPath: "/tmp/gancho-store")
        let top = GanchoCLI.topLevelErrorMessage(
            for: KeychainPassphraseStore.Failure.keyUnreachable)
        let mcp = GanchoCLI.storeOpenErrorMessage(
            for: KeychainPassphraseStore.Failure.keyUnreachable, directory: dir)
        #expect(top.contains("Make sure Gancho is running"))
        #expect(mcp.contains("Make sure Gancho is running"))
        #expect(mcp.contains(dir.path))

        let cliSourcesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/gancho", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(
            at: cliSourcesDir, includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "swift" }
        var callCount = 0
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let codeOnly = source.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")
            for slice in codeOnly.components(separatedBy: "GRDBClipboardStore.encrypted(")
                .dropFirst()
            {
                let args = slice.prefix { $0 != ")" }
                #expect(
                    args.contains("role: .auxiliary"),
                    "every CLI open must pass role: .auxiliary (\(file.lastPathComponent))")
                callCount += 1
            }
        }
        #expect(callCount == 1, "CLI and MCP should share one auxiliary open helper")
    }
}
