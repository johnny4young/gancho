/// Dead-simple flag parser: `--key value`, `--flag`, and positionals. No
/// dependency on swift-argument-parser — the surface is a handful of verbs.
struct CLIOptions {
    /// Switches that never take a value. Without this list `--json hello`
    /// would read `hello` as the value of `json` and lose the positional.
    static let switches: Set<String> = [
        "allow-secret", "csv", "include-sensitive", "json", "reveal", "write"
    ]

    private(set) var positionals: [String] = []
    private var values: [String: String] = [:]
    private var flags: Set<String> = []

    init(_ args: [String]) {
        var index = 0
        while index < args.count {
            let token = args[index]
            if token.hasPrefix("--") {
                let key = String(token.dropFirst(2))
                if !Self.switches.contains(key), index + 1 < args.count,
                    !args[index + 1].hasPrefix("--")
                {
                    values[key] = args[index + 1]
                    index += 2
                } else {
                    flags.insert(key)
                    index += 1
                }
            } else {
                positionals.append(token)
                index += 1
            }
        }
    }

    func value(_ key: String) -> String? { values[key] }
    func int(_ key: String) -> Int? { values[key].flatMap(Int.init) }
    func flag(_ key: String) -> Bool { flags.contains(key) }

    /// True when `key` was passed without a whole number after it, so a
    /// command can refuse instead of silently using its default.
    func hasMalformedInt(_ key: String) -> Bool {
        flags.contains(key) || (values[key] != nil && int(key) == nil)
    }
}
