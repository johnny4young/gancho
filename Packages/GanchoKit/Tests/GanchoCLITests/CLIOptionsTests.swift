import Testing

@testable import gancho

@Suite("gancho CLI — argument parsing")
struct CLIOptionsTests {
    @Test("Values, switches and positionals are told apart")
    func mixedArguments() {
        let options = CLIOptions(["hello", "world", "--limit", "5", "--json"])

        #expect(options.positionals == ["hello", "world"])
        #expect(options.int("limit") == 5)
        #expect(options.flag("json"))
        #expect(!options.hasMalformedInt("limit"))
    }

    @Test(
        "A switch never swallows the argument after it",
        arguments: ["allow-secret", "csv", "include-sensitive", "json", "reveal", "write"])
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
        "A number that is missing or not a number is reported, not defaulted",
        arguments: [["--limit", "abc"], ["--limit"], ["--limit", "--json"]])
    func malformedInt(arguments: [String]) {
        let options = CLIOptions(arguments)

        #expect(options.int("limit") == nil)
        #expect(options.hasMalformedInt("limit"))
    }

    @Test("An absent number option is not malformed")
    func absentInt() {
        #expect(!CLIOptions(["query"]).hasMalformedInt("limit"))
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
