import Testing

@testable import gancho

@Suite("gancho CLI — argument parsing")
struct CLIOptionsTests {
    @Test("Values, switches and positionals are told apart")
    func mixedArguments() {
        let options = CLIOptions(["hello", "world", "--limit", "5", "--json"])

        #expect(options.positionals == ["hello", "world"])
        #expect(options.int("limit") == 5)
        #expect(options.int("limit", in: 1...200, default: 25) == 5)
        #expect(options.flag("json"))
    }

    @Test(
        "A switch never swallows the argument after it",
        arguments: [
            "allow-secret", "csv", "include-sensitive", "json", "local-only", "print", "reveal",
            "write"
        ])
    func switchKeepsPositional(name: String) {
        let options = CLIOptions(["--\(name)", "target"])

        #expect(options.flag(name))
        #expect(options.value(name) == nil)
        #expect(options.positionals == ["target"])
    }

    @Test("A value option reads the next argument, wherever it sits")
    func valueOption() {
        let options = CLIOptions(["--mode", "regex", "a.+b"])

        #expect(options.value("mode") == "regex")
        #expect(options.positionals == ["a.+b"])
    }

    @Test(
        "A number that is missing, non-numeric, or out of range is refused, not defaulted",
        arguments: [
            ["--limit", "abc"], ["--limit"], ["--limit", "--json"], ["--limit", "0"],
            ["--limit", "-5"], ["--limit", "201"]
        ])
    func malformedOrOutOfRangeLimit(arguments: [String]) {
        let options = CLIOptions(arguments)

        #expect(options.int("limit", in: 1...200, default: 25) == nil)
    }

    @Test(
        "A missing or non-positive --expires-hours is refused instead of issuing a 7-day grant",
        arguments: [
            ["--expires-hours"], ["--expires-hours", "--write"], ["--expires-hours", "0"],
            ["--expires-hours", "-12"], ["--expires-hours", "soon"]
        ])
    func malformedExpiresHours(arguments: [String]) {
        let options = CLIOptions(arguments)

        #expect(options.int("expires-hours", in: 1...Int.max, default: 168) == nil)
    }

    @Test("An absent number option uses its default")
    func absentIntUsesDefault() {
        #expect(CLIOptions(["query"]).int("limit", in: 1...200, default: 25) == 25)
        #expect(CLIOptions(["--write"]).int("expires-hours", in: 1...Int.max, default: 168) == 168)
    }

    @Test("A value option passed without a value does not silently fall back to its default")
    func missingValueDoesNotDefault() {
        #expect(CLIOptions(["--scope", "--write"]).value("scope", default: "metadata").isEmpty)
        #expect(CLIOptions(["--scope"]).value("scope", default: "metadata").isEmpty)
        #expect(CLIOptions(["--write"]).value("scope", default: "metadata") == "metadata")
    }

    @Test("Repeating a value option lets the last occurrence win cleanly")
    func repeatedValueOptionUsesLastOccurrence() {
        #expect(
            CLIOptions(["--limit", "5", "--limit"]).int("limit", in: 1...200, default: 25) == nil)
        #expect(CLIOptions(["--limit", "--limit", "5"]).int("limit", in: 1...200, default: 25) == 5)
        #expect(
            CLIOptions(["--scope", "--scope", "all"]).value("scope", default: "metadata") == "all")
        #expect(
            CLIOptions(["--scope", "all", "--scope"]).value("scope", default: "metadata").isEmpty)
    }

    @Test("The default snippet title is the first line with visible text")
    func defaultTitle() {
        #expect(CLIFormatting.defaultTitle(from: "  \nreal title\nbody") == "real title")
        #expect(CLIFormatting.defaultTitle(from: " \n\t\n") == "Snippet")
        #expect(CLIFormatting.defaultTitle(from: String(repeating: "a", count: 60)).count == 60)

        let capped = CLIFormatting.defaultTitle(from: String(repeating: "a", count: 61))
        #expect(capped.count == 60)
        #expect(capped.hasSuffix("…"))
    }
}
