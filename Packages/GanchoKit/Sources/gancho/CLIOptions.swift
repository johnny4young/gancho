/// Dead-simple flag parser: `--key value`, `--flag`, and positionals. No
/// dependency on swift-argument-parser — the surface is a handful of verbs.
struct CLIOptions {
    /// Switches that never take a value. Without this list `--json hello`
    /// would read `hello` as the value of `json` and lose the positional.
    static let switches: Set<String> = [
        "allow-secret", "csv", "include-sensitive", "json", "local-only", "print", "reveal",
        "write"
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
                    flags.remove(key)
                    index += 2
                } else {
                    flags.insert(key)
                    values.removeValue(forKey: key)
                    index += 1
                }
            } else {
                positionals.append(token)
                index += 1
            }
        }
    }

    /// The first option this command doesn't know, value that is missing, or
    /// word past the first `positionals`. Nil when every argument is understood.
    func problem(
        values known: [String], switches: [String], positionals allowed: Int = 0
    ) -> String? {
        let unknown = Set(values.keys).union(flags).subtracting(known + switches).sorted()
        if let option = unknown.first { return "Unknown option: --\(option)" }
        if let option = known.first(where: flags.contains) { return "--\(option) needs a value." }
        return positionals.dropFirst(allowed).first.map { "Unexpected argument: \($0)" }
    }

    func value(_ key: String) -> String? { values[key] }
    func int(_ key: String) -> Int? { values[key].flatMap(Int.init) }
    func flag(_ key: String) -> Bool { flags.contains(key) }

    /// Returns the option's value when given, `fallback` when absent, or `""`
    /// when passed without a value so enum parsing refuses it.
    func value(_ key: String, default fallback: String) -> String {
        flags.contains(key) ? "" : (values[key] ?? fallback)
    }

    /// Parses an integer option when present: returns `fallback` when omitted,
    /// and `nil` when missing a value, non-numeric, or outside `range`.
    func int(_ key: String, in range: ClosedRange<Int>, default fallback: Int) -> Int? {
        guard flags.contains(key) || values[key] != nil else { return fallback }
        guard let parsed = int(key), range.contains(parsed) else { return nil }
        return parsed
    }
}
