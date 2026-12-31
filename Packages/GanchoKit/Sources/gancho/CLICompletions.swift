import Foundation
import GanchoKit

/// Shells supported by `gancho completions`.
enum CLIShell: String, CaseIterable, Sendable {
    case zsh
    case bash
    case fish
}

/// Pure, offline metadata and script generators for static shell completions.
/// Scripts never invoke `gancho` recursively or touch the store, Keychain, or network.
enum CLICompletions {
    enum OptionKind: Sendable, Equatable {
        case flag
        case value
        case choices([String])
        case file
    }

    struct OptionSpec: Sendable, Equatable {
        let name: String
        let description: String
        let kind: OptionKind

        var cliFlag: String { "--\(name)" }
    }

    struct CommandSpec: Sendable, Equatable {
        let name: String
        let description: String
        let options: [OptionSpec]
        let positionalChoices: [String]

        init(
            name: String,
            description: String,
            options: [OptionSpec] = [],
            positionalChoices: [String] = []
        ) {
            self.name = name
            self.description = description
            self.options = options
            self.positionalChoices = positionalChoices
        }
    }

    static let usageLine = "usage: gancho completions zsh|bash|fish"

    static let commands: [CommandSpec] =
        historyCommands + mcpCommands + utilityCommands

    private static let historyCommands: [CommandSpec] = [
        CommandSpec(
            name: "search",
            description: "Search clipboard history",
            options: [
                OptionSpec(name: "limit", description: "Maximum results", kind: .value),
                OptionSpec(
                    name: "mode",
                    description: "Search mode",
                    kind: .choices(ClipSearchQuery.Mode.allCases.map(\.rawValue))),
                OptionSpec(
                    name: "include-sensitive", description: "Include sensitive clips", kind: .flag),
                OptionSpec(name: "json", description: "Output JSON", kind: .flag)
            ]),
        CommandSpec(
            name: "copy",
            description: "Copy a clip to the clipboard",
            options: [
                OptionSpec(name: "reveal", description: "Allow sensitive clip copy", kind: .flag),
                OptionSpec(
                    name: "local-only", description: "Disable Universal Clipboard", kind: .flag)
            ]),
        CommandSpec(
            name: "save",
            description: "Save a snippet to the Library",
            options: [
                OptionSpec(name: "title", description: "Snippet title", kind: .value),
                OptionSpec(name: "language", description: "Syntax language", kind: .value),
                OptionSpec(
                    name: "content-base64", description: "Base64 UTF-8 content", kind: .value),
                OptionSpec(
                    name: "allow-secret", description: "Allow detected secret text", kind: .flag)
            ]),
        CommandSpec(
            name: "export",
            description: "Export history as JSON or CSV",
            options: [
                OptionSpec(name: "csv", description: "Export as CSV", kind: .flag),
                OptionSpec(
                    name: "include-sensitive", description: "Include sensitive clips", kind: .flag),
                OptionSpec(name: "out", description: "Output file path", kind: .file)
            ]),
        CommandSpec(
            name: "boards",
            description: "List board identifiers",
            options: [OptionSpec(name: "json", description: "Output JSON", kind: .flag)]),
        CommandSpec(name: "pin", description: "Pin a clip by ID"),
        CommandSpec(name: "unpin", description: "Unpin a clip by ID")
    ]

    private static let mcpCommands: [CommandSpec] = [
        CommandSpec(
            name: "mcp",
            description: "Run an authorized stdio MCP session",
            options: [OptionSpec(name: "grant", description: "Client grant ID", kind: .value)]),
        CommandSpec(name: "status", description: "Show store and MCP status"),
        CommandSpec(name: "enable", description: "Enable the local MCP server"),
        CommandSpec(name: "disable", description: "Disable the local MCP server"),
        CommandSpec(
            name: "grant",
            description: "Create an expiring MCP client grant",
            options: grantOptions),
        CommandSpec(
            name: "connect",
            description: "Create a grant and configure a client",
            options: [
                OptionSpec(
                    name: "client",
                    description: "Target MCP client",
                    kind: .choices(MCPClientKind.allCases.map(\.rawValue)))
            ] + sharedGrantOptions + [
                OptionSpec(name: "print", description: "Print config entry only", kind: .flag),
                OptionSpec(name: "config", description: "Config file path", kind: .file)
            ]),
        CommandSpec(name: "revoke", description: "Revoke a client grant by ID")
    ]

    private static let utilityCommands: [CommandSpec] = [
        CommandSpec(
            name: "completions",
            description: "Print static shell completion script",
            positionalChoices: CLIShell.allCases.map(\.rawValue)),
        CommandSpec(name: "help", description: "Show CLI usage")
    ]

    private static let sharedGrantOptions: [OptionSpec] = [
        OptionSpec(name: "board", description: "Board ID", kind: .value),
        OptionSpec(
            name: "scope",
            description: "Read scope",
            kind: .choices(MCPAccessScope.allCases.map(\.rawValue))),
        OptionSpec(name: "write", description: "Allow pin mutations", kind: .flag),
        OptionSpec(
            name: "time",
            description: "Relative time window",
            kind: .choices(MCPTimeScope.allCases.map(\.rawValue))),
        OptionSpec(name: "expires-hours", description: "Grant lifetime in hours", kind: .value)
    ]

    private static let grantOptions: [OptionSpec] =
        [OptionSpec(name: "client", description: "Client name", kind: .value)]
        + sharedGrantOptions

    /// Parses exactly one shell name, case-insensitively.
    static func parseShell(_ args: [String]) -> CLIShell? {
        guard args.count == 1 else { return nil }
        return CLIShell(rawValue: args[0].lowercased())
    }

    static func script(for shell: CLIShell) -> String {
        switch shell {
        case .zsh: zshScript()
        case .bash: bashScript()
        case .fish: fishScript()
        }
    }

    // MARK: - Zsh

    private static func zshScript() -> String {
        let commandList = commands.map {
            "        '\($0.name):\(zshDescription($0.description))'"
        }.joined(separator: "\n")

        let cases = commands.compactMap(zshCaseBlock).joined(separator: "\n")

        return """
            #compdef gancho

            _gancho() {
              local context state state_descr line
              typeset -A opt_args

              _arguments -C \\
                '1:command:->command' \\
                '*::arg:->args'

              case "$state" in
                command)
                  local -a commands=(
            \(commandList)
                  )
                  _describe -t commands 'gancho command' commands
                  ;;
                args)
                  case "${words[1]}" in
            \(cases)
                  esac
                  ;;
              esac
            }

            if [[ "${funcstack[1]-}" = _gancho ]]; then
              _gancho "$@"
            elif (( $+functions[compdef] )); then
              compdef _gancho gancho
            fi
            """
    }

    private static func zshCaseBlock(for command: CommandSpec) -> String? {
        var specs: [String] = command.options.map(zshOptionSpec)
        if !command.positionalChoices.isEmpty {
            let values = command.positionalChoices.joined(separator: " ")
            specs.append("'1:shell:(\(values))'")
        }
        guard !specs.isEmpty else { return nil }
        let argsBody = specs.map { "          \($0)" }.joined(separator: " \\\n")
        return """
                    \(command.name))
                      _arguments \\
            \(argsBody)
                      ;;
            """
    }

    private static func zshOptionSpec(_ option: OptionSpec) -> String {
        let desc = zshDescription(option.description)
        switch option.kind {
        case .flag:
            return "'\(option.cliFlag)[\(desc)]'"
        case .value:
            return "'\(option.cliFlag)[\(desc)]:value:'"
        case .choices(let values):
            return "'\(option.cliFlag)[\(desc)]:value:(\(values.joined(separator: " ")))'"
        case .file:
            return "'\(option.cliFlag)[\(desc)]:path:_files'"
        }
    }

    // MARK: - Bash

    private static func bashScript() -> String {
        let commandNames = commands.map(\.name).joined(separator: " ")
        let cases = commands.compactMap(bashCaseBlock).joined(separator: "\n")

        return """
            # Static shell completions for gancho.
            _gancho_completions() {
              local cur prev cmd
              cur="${COMP_WORDS[COMP_CWORD]}"
              prev="${COMP_WORDS[COMP_CWORD-1]}"

              if [[ "$COMP_CWORD" -eq 1 ]]; then
                COMPREPLY=( $(compgen -W "\(commandNames)" -- "$cur") )
                return 0
              fi

              cmd="${COMP_WORDS[1]}"
              case "$cmd" in
            \(cases)
              esac
            }

            complete -F _gancho_completions gancho
            """
    }

    private static func bashCaseBlock(for command: CommandSpec) -> String? {
        guard !command.options.isEmpty || !command.positionalChoices.isEmpty else { return nil }
        var lines: [String] = ["    \(command.name))"]

        if !command.positionalChoices.isEmpty {
            let values = command.positionalChoices.joined(separator: " ")
            lines.append("      if [[ \"$COMP_CWORD\" -eq 2 ]]; then")
            lines.append("        COMPREPLY=( $(compgen -W \"\(values)\" -- \"$cur\") )")
            lines.append("      fi")
        }

        let valueBranches = command.options.compactMap { option -> String? in
            switch option.kind {
            case .choices(let values):
                let joined = values.joined(separator: " ")
                return
                    "        \(option.cliFlag)) COMPREPLY=( $(compgen -W \"\(joined)\" -- \"$cur\") ); return 0 ;;"
            case .file:
                return
                    "        \(option.cliFlag)) local IFS=$'\\n'; COMPREPLY=( $(compgen -f -- \"$cur\") ); return 0 ;;"
            case .value:
                return "        \(option.cliFlag)) return 0 ;;"
            case .flag:
                return nil
            }
        }
        if !valueBranches.isEmpty {
            lines.append("      case \"$prev\" in")
            lines.append(contentsOf: valueBranches)
            lines.append("      esac")
        }

        if !command.options.isEmpty {
            let flags = command.options.map(\.cliFlag).joined(separator: " ")
            lines.append("      COMPREPLY=( $(compgen -W \"\(flags)\" -- \"$cur\") )")
        }

        lines.append("      ;;")
        return lines.joined(separator: "\n")
    }

    // MARK: - Fish

    private static func fishScript() -> String {
        var lines: [String] = [
            "# Static shell completions for gancho.",
            "complete -c gancho -f"
        ]
        for command in commands {
            let desc = singleQuoted(command.description)
            lines.append(
                "complete -c gancho -n '__fish_use_subcommand' -a '\(command.name)' -d '\(desc)'"
            )
        }
        for command in commands {
            for option in command.options {
                lines.append(fishOptionLine(command: command.name, option: option))
            }
            if !command.positionalChoices.isEmpty {
                let choices = command.positionalChoices.joined(separator: " ")
                let guardExpr =
                    "__fish_seen_subcommand_from \(command.name); "
                    + "and not __fish_seen_subcommand_from \(choices)"
                lines.append("complete -c gancho -n '\(guardExpr)' -a '\(choices)'")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func fishOptionLine(command: String, option: OptionSpec) -> String {
        let prefix =
            "complete -c gancho -n '__fish_seen_subcommand_from \(command)' -l '\(option.name)'"
        let desc = "-d '\(singleQuoted(option.description))'"
        switch option.kind {
        case .flag:
            return "\(prefix) \(desc)"
        case .value:
            return "\(prefix) -r \(desc)"
        case .choices(let values):
            return "\(prefix) -r -a '\(values.joined(separator: " "))' \(desc)"
        case .file:
            return "\(prefix) -r -F \(desc)"
        }
    }

    private static func zshDescription(_ text: String) -> String {
        let escaped =
            text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: ":", with: "\\:")
            .replacingOccurrences(of: "[", with: "\\[")
            .replacingOccurrences(of: "]", with: "\\]")
        return singleQuoted(escaped)
    }

    private static func singleQuoted(_ text: String) -> String {
        text.replacingOccurrences(of: "'", with: "'\\''")
    }
}
