import Testing

/// A notification observer with `queue: .main` makes the posting thread wait for
/// main. AppKit writes defaults while it initializes its font classes, holding a
/// lock that main needs, so one such observer can hang the launch.
@Suite("Defaults observers never block the writing thread")
struct DefaultsObserverGuardTests {
    @Test func defaultsObserversDoNotWaitForMain() throws {
        let observer =
            #"addObserver\(\s*forName:\s*UserDefaults\.didChangeNotification,\s*object:[^,]+,\s*queue:"#
        let all = try DesignTokenGuardTests.matches(of: observer)
        let blocking = try DesignTokenGuardTests.matches(of: observer + #"(?!\s*nil\b)"#)
        #expect(!all.isEmpty, "the pattern no longer finds the defaults observers")
        #expect(blocking.isEmpty, "use queue: nil and hop with a Task: \(blocking)")
    }
}
