import Foundation
import GanchoKit
import Testing

@testable import gancho

@Suite("gancho CLI — static shell completions")
struct CLICompletionsTests {
    @Test("The help text completions read lists exactly what each command accepts")
    func helpMatchesTheParser() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/gancho")
        let cli = try String(
            contentsOf: sources.appendingPathComponent("GanchoCLI.swift"), encoding: .utf8)
        let connect = try String(
            contentsOf: sources.appendingPathComponent("GanchoCLI+Connect.swift"), encoding: .utf8)

        var parsed: [String: Set<String>] = [:]
        for match in cli.matches(of: /case "([a-z]+)".*: .*?(run[A-Za-z]+|printUsage)\(/) {
            let body =
                match.2 == "runConnect"
                ? connect
                : cli.components(separatedBy: "static func \(match.2)(").last?
                    .components(separatedBy: "\n    }\n").first ?? ""
            let flags = body.matches(of: /options\.(?:value|int|flag)\("([a-z0-9-]+)"/)
            parsed[String(match.1)] = Set(flags.map { "--\($0.1)" })
        }

        let completed = Dictionary(
            uniqueKeysWithValues: CLICompletions.commands.map {
                ($0.name, Set($0.options.map(\.flag)))
            })
        #expect(completed == parsed)
        let options: [CLICompletions.Option] = CLICompletions.commands.flatMap(\.options)
        let switches: [String] = options.filter { $0.value == nil }.map(\.flag)
        let expected: [String] = CLIOptions.switches.map { "--\($0)" }
        #expect(Set(switches) == Set(expected))
    }

    @Test("The help text lists every value of each enum option")
    func choicesMatchTheEnums() {
        let expected = [
            "--mode": Set(ClipSearchQuery.Mode.allCases.map(\.rawValue)),
            "--scope": Set(MCPAccessScope.allCases.map(\.rawValue)),
            "--time": Set(MCPTimeScope.allCases.map(\.rawValue)),
            "--client": Set(MCPClientKind.allCases.map(\.rawValue))
        ]
        var seen: Set<String> = []
        for option in CLICompletions.commands.flatMap(\.options) {
            guard case .choices(let choices) = option.value else { continue }
            #expect(Set(choices) == expected[option.flag], "\(option.flag)")
            seen.insert(option.flag)
        }
        #expect(seen == Set(expected.keys))
    }

    @Test(
        "Scripts parse in the shells this Mac has",
        arguments: ["/bin/zsh", "/bin/bash", "/opt/homebrew/bin/fish"].filter {
            FileManager.default.isExecutableFile(atPath: $0)
        })
    func scriptsParse(shell: String) throws {
        let script = try #require(CLICompletions.script(for: (shell as NSString).lastPathComponent))
        #expect(try run(shell, ["-n"], script).status == 0)
    }

    @Test(
        "The system bash completes commands, flags and choices",
        arguments: [
            (["ex"], "export"),
            (["export", "--o"], "--out"),
            // A flag that takes a value never offers flags in its place; an
            // empty answer lets readline complete and quote the file name.
            (["export", "--out", ""], ""),
            (["search", "--mode", "f"], "fuzzy"),
            (["connect", "--client", "claude-c"], "claude-code"),
            (["grant", "--client", ""], ""),
            (["completions", ""], "zsh bash fish"),
            (["completions", "zsh", ""], ""),
            (["pin", ""], "")
        ] as [([String], String)])
    func bashCompletes(words: [String], expected: String) throws {
        let script = try #require(CLICompletions.script(for: "bash"))
        let line = words.map { "'\($0)'" }.joined(separator: " ")
        let result = try run(
            "/bin/bash", ["--norc", "--noprofile"],
            "\(script)\nCOMP_WORDS=(gancho \(line)); COMP_CWORD=\(words.count)\n"
                + "_gancho; echo \"${COMPREPLY[*]}\"\n")
        #expect(result.output == expected + "\n")
    }

    @Test("Only the three shells have a script")
    func unknownShells() {
        #expect(CLICompletions.script(for: "powershell") == nil)
        #expect(CLICompletions.script(for: "") == nil)
    }

    private func run(
        _ shell: String, _ arguments: [String], _ input: String
    ) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = arguments
        process.environment = [:]
        let (stdin, stdout) = (Pipe(), Pipe())
        process.standardInput = stdin
        process.standardOutput = stdout
        try process.run()
        try stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        let output = try stdout.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        return (process.terminationStatus, String(bytes: output, encoding: .utf8) ?? "")
    }
}
