import Foundation
import GanchoKit
import Testing

@testable import gancho

@Suite("gancho CLI — static shell completions")
struct CLICompletionsTests {
    @Test("parseShell accepts supported shells case-insensitively and rejects invalid args")
    func parseShellValidation() {
        #expect(CLICompletions.parseShell(["zsh"]) == .zsh)
        #expect(CLICompletions.parseShell(["bash"]) == .bash)
        #expect(CLICompletions.parseShell(["fish"]) == .fish)
        #expect(CLICompletions.parseShell(["ZSH"]) == .zsh)
        #expect(CLICompletions.parseShell(["Bash"]) == .bash)
        #expect(CLICompletions.parseShell(["FISH"]) == .fish)

        #expect(CLICompletions.parseShell([]) == nil)
        #expect(CLICompletions.parseShell(["powershell"]) == nil)
        #expect(CLICompletions.parseShell(["tcsh"]) == nil)
        #expect(CLICompletions.parseShell(["zsh", "extra"]) == nil)
        #expect(CLICompletions.parseShell(["--json"]) == nil)
    }

    @Test("Every subcommand in GanchoCLI.swift appears in all shell scripts")
    func coversAllSubcommands() throws {
        let dispatched = try dispatchedSubcommands()
        #expect(!dispatched.isEmpty)
        for shell in CLIShell.allCases {
            let script = CLICompletions.script(for: shell)
            let tokens = commandTokens(in: script, for: shell)
            for command in dispatched {
                #expect(
                    tokens.contains(command),
                    "\(shell.rawValue) completion script is missing subcommand '\(command)'")
            }
        }
    }

    @Test("Every CLI switch and value option appears in all shell scripts")
    func coversAllOptions() {
        let valueOptions = [
            "limit", "mode", "title", "language", "content-base64", "out",
            "grant", "client", "board", "scope", "time", "expires-hours", "config"
        ]
        let allOptions = Array(CLIOptions.switches) + valueOptions
        for shell in CLIShell.allCases {
            let script = CLICompletions.script(for: shell)
            for option in allOptions {
                let expected = shell == .fish ? "'\(option)'" : "--\(option)"
                #expect(
                    script.contains(expected),
                    "\(shell.rawValue) completion script is missing option '--\(option)'")
            }
        }
    }

    @Test("Every CaseIterable enum value appears in all shell scripts")
    func coversAllEnumChoices() {
        let values =
            ClipSearchQuery.Mode.allCases.map(\.rawValue)
            + MCPAccessScope.allCases.map(\.rawValue)
            + MCPTimeScope.allCases.map(\.rawValue)
            + MCPClientKind.allCases.map(\.rawValue)
            + CLIShell.allCases.map(\.rawValue)

        for shell in CLIShell.allCases {
            let script = CLICompletions.script(for: shell)
            let tokens = choiceTokens(in: script, for: shell)
            for value in values {
                #expect(
                    tokens.contains(value),
                    "\(shell.rawValue) completion script is missing choice '\(value)'")
            }
        }
    }

    @Test("Scripts stay offline and never invoke gancho or touch the store")
    func scriptsAreOfflineAndStatic() {
        let forbidden = [
            "GANCHO_STORE_DIR", "gancho search", "gancho boards", "gancho status",
            "sqlite", "pbpaste"
        ]
        for shell in CLIShell.allCases {
            let script = CLICompletions.script(for: shell)
            for term in forbidden {
                #expect(
                    !script.contains(term),
                    "\(shell.rawValue) completion script must not contain '\(term)'")
            }
        }
    }

    @Test("zsh and bash scripts parse cleanly (and fish when installed)")
    func scriptsHaveValidShellSyntax() throws {
        try assertShellSyntax(
            shell: .zsh, command: "/usr/bin/env", arguments: ["zsh", "-n"])
        try assertShellSyntax(
            shell: .bash, command: "/usr/bin/env", arguments: ["bash", "-n"])

        if commandExists("fish") {
            try assertShellSyntax(
                shell: .fish, command: "/usr/bin/env", arguments: ["fish", "--no-execute"])
        }
    }

    @Test("zsh script evaluates cleanly under set -u")
    func zshScriptEvaluatesUnderNoUnset() throws {
        try assertShellSyntax(
            shell: .zsh,
            command: "/usr/bin/env",
            arguments: ["zsh", "-fc", "set -u; eval \"$(cat)\""])
    }

    private func commandTokens(in script: String, for shell: CLIShell) -> Set<String> {
        switch shell {
        case .zsh:
            return regexFirstCaptures(in: script, pattern: #"(?m)^\s*'([a-z][a-z0-9-]*):"#)
        case .bash:
            let matches = regexFirstCaptures(
                in: script, pattern: #"COMP_CWORD"\s+-eq\s+1[\s\S]*?compgen -W "([^"]*)""#)
            return splitWhitespace(matches)
        case .fish:
            return regexFirstCaptures(
                in: script, pattern: #"__fish_use_subcommand'\s+-a\s+'([^']*)'"#)
        }
    }

    private func choiceTokens(in script: String, for shell: CLIShell) -> Set<String> {
        switch shell {
        case .zsh:
            return splitWhitespace(
                regexFirstCaptures(in: script, pattern: #":(?:value|shell):\(([^)]*)\)"#))
        case .bash:
            let positional = regexFirstCaptures(
                in: script,
                pattern: #"COMP_CWORD"\s+-eq\s+2[\s\S]*?compgen -W "([^"]*)""#)
            let optionChoices = regexFirstCaptures(
                in: script,
                pattern: #"\)\s+COMPREPLY=\( \$\(compgen -W "([^"]*)""#)
            return splitWhitespace(positional.union(optionChoices))
        case .fish:
            let lines = script.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.contains("__fish_use_subcommand") }
            return splitWhitespace(
                regexFirstCaptures(
                    in: lines.joined(separator: "\n"), pattern: #"-a '([^']*)'"#))
        }
    }

    private func splitWhitespace(_ groups: Set<String>) -> Set<String> {
        var result: Set<String> = []
        for group in groups {
            for token in group.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
                result.insert(String(token))
            }
        }
        return result
    }

    private func regexFirstCaptures(in text: String, pattern: String) -> Set<String> {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        var results: Set<String> = []
        for match in regex.matches(in: text, range: range) where match.numberOfRanges > 1 {
            if let captureRange = Range(match.range(at: 1), in: text) {
                results.insert(String(text[captureRange]))
            }
        }
        return results
    }

    private func assertShellSyntax(
        shell: CLIShell, command: String, arguments: [String]
    ) throws {
        let script = CLICompletions.script(for: shell)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command)
        process.arguments = arguments
        let stdinPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardError = stderrPipe
        process.standardOutput = Pipe()

        try process.run()
        try stdinPipe.fileHandleForWriting.write(contentsOf: Data(script.utf8))
        try stdinPipe.fileHandleForWriting.close()
        process.waitUntilExit()

        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        let stderr = String(data: stderrData, encoding: .utf8) ?? ""
        #expect(
            process.terminationStatus == 0,
            "\(shell.rawValue) syntax check failed (\(process.terminationStatus)): \(stderr)")
    }

    private func commandExists(_ name: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["which", name]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func dispatchedSubcommands() throws -> [String] {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // GanchoCLITests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // GanchoKit
            .deletingLastPathComponent()  // Packages
            .deletingLastPathComponent()  // repo root
        let cli = repoRoot.appendingPathComponent(
            "Packages/GanchoKit/Sources/gancho/GanchoCLI.swift")
        let source = try String(contentsOf: cli, encoding: .utf8)
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
        var inSwitch = false
        var commands: [String] = []
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == "switch command {" {
                inSwitch = true
                continue
            }
            guard inSwitch else { continue }
            if line == "default:" { break }
            guard line.hasPrefix("case \""), let firstEnd = line.dropFirst(6).firstIndex(of: "\"")
            else { continue }
            commands.append(String(line.dropFirst(6)[..<firstEnd]))
        }
        return commands
    }
}
