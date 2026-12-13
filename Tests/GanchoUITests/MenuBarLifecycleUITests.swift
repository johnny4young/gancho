import AppKit
import XCTest

/// Black-box coverage for Gancho's single-process menu-bar lifetime contract.
/// Normal launches run as a menu-bar accessory; if macOS hides or removes the
/// status item, Gancho pauses capture and surfaces in the Dock instead of
/// terminating or recording invisibly.
final class MenuBarLifecycleUITests: XCTestCase {
    #if DEBUG
        private let ganchoBundleID = "com.johnny4young.gancho.debug"
    #else
        private let ganchoBundleID = "com.johnny4young.gancho"
    #endif

    @MainActor
    func testPlainLaunchUsesAccessoryActivationPolicy() throws {
        let preExistingPIDs = runningGanchoPIDs()
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-use-temp-durable-store", "-start-capture-paused",
            "-ui-test-defaults-suite", defaultsSuiteName()
        ]
        app.launch()
        defer { app.terminate() }

        waitForAppToStart(app)
        let runningApp = try waitForLaunchedGancho(excluding: preExistingPIDs)
        XCTAssertEqual(
            runningApp.activationPolicy, .accessory,
            "Gancho must launch as a menu-bar accessory without a Dock presence")
    }

    @MainActor
    func testAffordanceLossFallsBackToDockWithoutTerminating() throws {
        let preExistingPIDs = runningGanchoPIDs()
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-use-temp-durable-store", "-start-capture-paused",
            "-remove-menu-bar-affordance-after-launch", "-ui-test-defaults-suite",
            defaultsSuiteName()
        ]
        app.launch()
        defer { if app.state != .notRunning { app.terminate() } }

        waitForAppToStart(app)
        let mainApp = try waitForLaunchedGancho(excluding: preExistingPIDs)
        XCTAssertTrue(
            waitForActivationPolicy(.regular, of: mainApp, timeout: 10),
            "Losing the menu-bar icon must surface Gancho in the Dock instead of hiding it")
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertFalse(
            mainApp.isTerminated,
            "Losing the menu-bar icon must keep Gancho alive in Dock fallback")
    }

    /// Covers the way back: the icon returning while Gancho is `.regular` in the Dock.
    @MainActor
    func testRestoredAffordanceLeavesDockFallback() throws {
        let preExistingPIDs = runningGanchoPIDs()
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-use-temp-durable-store", "-start-capture-paused",
            "-remove-menu-bar-affordance-after-launch",
            "-restore-menu-bar-affordance-after", "4",
            "-ui-test-defaults-suite", defaultsSuiteName()
        ]
        app.launch()
        defer { if app.state != .notRunning { app.terminate() } }

        waitForAppToStart(app)
        let mainApp = try waitForLaunchedGancho(excluding: preExistingPIDs)
        XCTAssertTrue(
            waitForActivationPolicy(.regular, of: mainApp, timeout: 10),
            "Losing the menu-bar icon must surface Gancho in the Dock first")
        XCTAssertTrue(
            waitForActivationPolicy(.accessory, of: mainApp, timeout: 15),
            "A returning menu-bar icon must take Gancho out of the Dock")
        XCTAssertFalse(mainApp.isTerminated)
    }

    // MARK: - Process observation

    private func defaultsSuiteName() -> String {
        "com.johnny4young.gancho.uitests.menu-bar-lifecycle.\(UUID().uuidString)"
    }

    @MainActor
    private func runningGanchoPIDs() -> Set<pid_t> {
        Set(
            NSRunningApplication.runningApplications(withBundleIdentifier: ganchoBundleID)
                .filter { $0.executableURL?.lastPathComponent == "Gancho" }
                .map(\.processIdentifier))
    }

    @MainActor
    private func waitForLaunchedGancho(
        excluding existingPIDs: Set<pid_t>, timeout: TimeInterval = 5
    ) throws -> NSRunningApplication {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let launched = NSRunningApplication.runningApplications(
                withBundleIdentifier: ganchoBundleID
            ).first(where: {
                $0.executableURL?.lastPathComponent == "Gancho"
                    && !existingPIDs.contains($0.processIdentifier)
            }) {
                return launched
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return try XCTUnwrap(
            NSRunningApplication.runningApplications(
                withBundleIdentifier: ganchoBundleID
            ).first { $0.executableURL?.lastPathComponent == "Gancho" },
            "Gancho process must appear after launch")
    }

    @MainActor
    private func waitForAppToStart(_ app: XCUIApplication) {
        let deadline = Date().addingTimeInterval(5)
        while app.state == .notRunning && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertNotEqual(app.state, .notRunning, "Gancho must finish launching")
    }

    @MainActor
    private func waitForActivationPolicy(
        _ policy: NSApplication.ActivationPolicy,
        of application: NSRunningApplication,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if application.activationPolicy == policy { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return application.activationPolicy == policy
    }
}
