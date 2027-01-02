import Foundation

/// Static shell completions, generated from the help text so the two cannot
/// drift apart. The scripts never run `gancho`, so they never read the history.
enum CLICompletions {
    struct Command: Sendable {
        let name: String
        var operand: Value?
        var options: [Option] = []
    }

    struct Option: Sendable {
        let flag: String
        var value: Value?
    }

    enum Value: Sendable {
        case choices([String])
        case path
        case text

        init(placeholder: String) {
            let choices = placeholder.split(separator: "|").map(String.init)
            self = choices.count > 1 ? .choices(choices) : placeholder == "path" ? .path : .text
        }
    }

    static let commands = parse(usage: GanchoCLI.usage)

    static func script(for shell: String) -> String? {
        switch shell {
        case "zsh": zsh
        case "bash": bash
        case "fish": fish
        default: nil
        }
    }

    /// Reads the synopsis block: `gancho <verb>` opens a command, and a bare
    /// word belongs to the flag before it, or is the command's operand.
    private static func parse(usage: String) -> [Command] {
        let synopsis =
            usage.components(separatedBy: "USAGE:\n").last?
            .components(separatedBy: "\n\n").first ?? ""
        var commands: [Command] = []
        for entry in synopsis.components(separatedBy: "gancho ").dropFirst() {
            let words = entry.split { " \n[]<>".contains($0) }.map(String.init)
            var command = Command(name: words[0])
            var flagTakesValue = false
            for word in words.dropFirst() where word != "|" {
                if word.hasPrefix("--") {
                    command.options.append(Option(flag: word))
                } else if flagTakesValue {
                    command.options[command.options.count - 1].value = Value(placeholder: word)
                } else {
                    command.operand = Value(placeholder: word)
                }
                flagTakesValue = word.hasPrefix("--")
            }
            commands.append(command)
        }
        return commands
    }

    private static var names: String { commands.map(\.name).joined(separator: " ") }

    // MARK: - zsh

    private static var zsh: String {
        let cases = commands.compactMap { command -> String? in
            var specs = command.options.map { option in
                switch option.value {
                case nil: "'\(option.flag)'"
                case .choices(let choices): "'\(option.flag): :(\(choices.joined(separator: " ")))'"
                case .path: "'\(option.flag): :_files'"
                case .text: "'\(option.flag): : '"
                }
            }
            switch command.operand {
            case nil: break
            case .choices(let choices): specs.append("'1: :(\(choices.joined(separator: " ")))'")
            // Without an operand spec zsh stops offering flags after the first word.
            case .path, .text: if !specs.isEmpty { specs.append("'*: :()'") }
            }
            guard !specs.isEmpty else { return nil }
            return "    \(command.name)) _arguments \(specs.joined(separator: " ")) ;;"
        }
        // Homebrew autoloads the file as the function itself; `source` has to register it.
        return """
            #compdef gancho
            _gancho() {
              if (( CURRENT == 2 )); then
                compadd -- \(names)
                return
              fi
              shift words
              (( CURRENT-- ))
              case $words[1] in
            \(cases.joined(separator: "\n"))
              esac
            }
            if [[ "${funcstack[1]-}" == _gancho ]]; then
              _gancho "$@"
            else
              compdef _gancho gancho
            fi
            """
    }

    // MARK: - bash

    /// `-o default` hands an empty answer to readline, which completes and
    /// quotes file names. macOS ships bash 3.2, without `compopt` to do it per flag.
    private static var bash: String {
        var cases: [String] = []
        for command in commands {
            for option in command.options {
                guard let value = option.value else { continue }
                let pattern = "    \"\(command.name) \(option.flag)\")"
                if case .choices(let choices) = value {
                    cases.append("\(pattern) words=\"\(choices.joined(separator: " "))\" ;;")
                } else {
                    cases.append("\(pattern) return ;;")
                }
            }
            if case .choices(let choices) = command.operand {
                cases.append(
                    "    \"\(command.name) \(command.name)\") "
                        + "words=\"\(choices.joined(separator: " "))\" ;;")
            }
            if !command.options.isEmpty {
                let flags = command.options.map(\.flag).joined(separator: " ")
                cases.append("    \"\(command.name) \"*) words=\"\(flags)\" ;;")
            }
        }
        return """
            _gancho() {
              local words="" cur="${COMP_WORDS[COMP_CWORD]}"
              case "${COMP_WORDS[1]} ${COMP_WORDS[COMP_CWORD-1]}" in
            \(cases.joined(separator: "\n"))
              esac
              [[ $COMP_CWORD -eq 1 ]] && words="\(names)"
              COMPREPLY=($(compgen -W "$words" -- "$cur"))
            }
            complete -o default -F _gancho gancho
            """
    }

    // MARK: - fish

    /// Fish's own `__fish_seen_subcommand_from` also matches later words, such as a query.
    private static var fish: String {
        var lines = [
            """
            function __gancho_verb
                set -l words (commandline -poc)
                test "$words[2]" = "$argv"
            end
            """,
            "complete -c gancho -f",
            "complete -c gancho -n __gancho_verb -a '\(names)'"
        ]
        for command in commands {
            let prefix = "complete -c gancho -n '__gancho_verb \(command.name)"
            for option in command.options {
                let name = option.flag.dropFirst(2)
                let value =
                    switch option.value {
                    case nil: ""
                    case .choices(let choices): " -x -a '\(choices.joined(separator: " "))'"
                    case .path: " -r -F"
                    case .text: " -x"
                    }
                lines.append("\(prefix)' -l \(name)\(value)")
            }
            if case .choices(let choices) = command.operand {
                let words = choices.joined(separator: " ")
                lines.append(
                    "\(prefix); and not __fish_seen_subcommand_from \(words)' -a '\(words)'")
            }
        }
        return lines.joined(separator: "\n")
    }
}
