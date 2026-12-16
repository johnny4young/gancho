#if os(macOS)
    import AppKit
    import Testing

    @testable import GanchoAppCore

    /// Hand-cranked checks: the tests fire them, so no wall-clock time passes.
    @MainActor
    private final class CheckClock {
        final class Pending {
            let delay: TimeInterval
            let tolerance: TimeInterval
            let action: @MainActor @Sendable () -> Void
            var isLive = true

            init(
                delay: TimeInterval, tolerance: TimeInterval,
                action: @escaping @MainActor @Sendable () -> Void
            ) {
                self.delay = delay
                self.tolerance = tolerance
                self.action = action
            }
        }

        private(set) var scheduled: [Pending] = []
        var live: [Pending] { scheduled.filter(\.isLive) }

        func schedule(
            _ delay: TimeInterval, _ tolerance: TimeInterval,
            _ action: @escaping @MainActor @Sendable () -> Void
        ) -> @MainActor () -> Void {
            let pending = Pending(delay: delay, tolerance: tolerance, action: action)
            scheduled.append(pending)
            return { pending.isLive = false }
        }

        func fire() {
            guard let pending = live.last else {
                Issue.record("no check is pending")
                return
            }
            pending.isLive = false
            pending.action()
        }
    }

    @MainActor
    private final class Affordance {
        var isPresent = true
        var lostCount = 0
    }

    @Suite("Menu-bar affordance watchdog — events, with a slow check at rest")
    @MainActor
    struct MenuBarAffordanceWatchdogTests {
        private let timing = MenuBarAffordanceWatchdog.Timing(afterEvent: 1, idle: 10)

        private func makeWatchdog(
            _ affordance: Affordance, _ clock: CheckClock
        ) -> MenuBarAffordanceWatchdog {
            MenuBarAffordanceWatchdog(
                isPresent: { affordance.isPresent },
                onLost: { affordance.lostCount += 1 },
                timing: timing,
                schedule: clock.schedule)
        }

        @Test("The first check comes one event delay after start, then it rests")
        func startsWithAnEventCheckThenRests() {
            let affordance = Affordance()
            let clock = CheckClock()
            let watchdog = makeWatchdog(affordance, clock)
            watchdog.start()
            #expect(clock.live.map(\.delay) == [1])

            clock.fire()
            clock.fire()

            #expect(clock.live.map(\.delay) == [10])
            #expect(clock.live.map(\.tolerance) == [1])
            #expect(affordance.lostCount == 0)
        }

        @Test("An event replaces the slow check with one an event delay away")
        func anEventBringsTheCheckForward() {
            let affordance = Affordance()
            let clock = CheckClock()
            let watchdog = makeWatchdog(affordance, clock)
            watchdog.start()
            clock.fire()

            watchdog.affordanceMayHaveChanged()

            #expect(clock.live.map(\.delay) == [1])
            #expect(clock.live.map(\.tolerance) == [0])
        }

        @Test("A burst of events never brings a pending event check closer")
        func aBurstKeepsThePendingCheck() {
            let affordance = Affordance()
            let clock = CheckClock()
            let watchdog = makeWatchdog(affordance, clock)
            watchdog.start()
            clock.fire()

            watchdog.affordanceMayHaveChanged()
            watchdog.affordanceMayHaveChanged()
            watchdog.affordanceMayHaveChanged()

            #expect(clock.scheduled.count == 3, "start, rest, one event check")
            #expect(clock.live.count == 1)
        }

        @Test("An announced loss is reported at the event check, once")
        func anAnnouncedLossIsReportedOnce() {
            let affordance = Affordance()
            let clock = CheckClock()
            let watchdog = makeWatchdog(affordance, clock)
            watchdog.start()
            clock.fire()

            affordance.isPresent = false
            watchdog.affordanceMayHaveChanged()
            clock.fire()

            #expect(affordance.lostCount == 1)
            #expect(clock.live.isEmpty)
            watchdog.affordanceMayHaveChanged()
            #expect(clock.live.isEmpty, "nothing runs after the loss")
        }

        @Test("A loss no event announced is caught by the slow check")
        func aSilentLossIsCaughtAtRest() {
            let affordance = Affordance()
            let clock = CheckClock()
            let watchdog = makeWatchdog(affordance, clock)
            watchdog.start()
            clock.fire()

            affordance.isPresent = false
            #expect(clock.live.map(\.delay) == [10])
            clock.fire()

            #expect(affordance.lostCount == 1)
        }

        @Test("Stop cancels the pending check and ignores later events")
        func stopCancels() {
            let affordance = Affordance()
            let clock = CheckClock()
            let watchdog = makeWatchdog(affordance, clock)
            watchdog.start()
            watchdog.stop()
            watchdog.affordanceMayHaveChanged()

            #expect(clock.live.isEmpty)
            #expect(affordance.lostCount == 0)
        }

        // Pins the trade-off on purpose: changing it is a product decision.
        @Test("Standard timing keeps 0.75 s after an event and checks every 5 s at rest")
        func standardTiming() {
            #expect(MenuBarAffordanceWatchdog.Timing.standard.afterEvent == 0.75)
            #expect(MenuBarAffordanceWatchdog.Timing.standard.idle == 5)
        }

        @Test("The sentinel reports its host leaving and joining a window, unseen")
        func sentinelReportsWindowChanges() {
            var changes = 0
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 40, height: 20), styleMask: .borderless,
                backing: .buffered, defer: true)
            let host = NSView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
            let sentinel = WindowChangeSentinel { changes += 1 }
            host.addSubview(sentinel)
            #expect(changes == 0)

            window.contentView?.addSubview(host)
            #expect(changes == 1)
            host.removeFromSuperview()
            #expect(changes == 2)
            #expect(sentinel.isHidden)
            #expect(!sentinel.isAccessibilityElement())
        }

        @Test("Watchdog with onRestored reports loss once, keeps watching, and reports recovery")
        func reportsLossAndRecoveryTransitions() {
            let affordance = Affordance()
            var restoredCount = 0
            let clock = CheckClock()
            let watchdog = MenuBarAffordanceWatchdog(
                isPresent: { affordance.isPresent },
                onLost: { affordance.lostCount += 1 },
                onRestored: { restoredCount += 1 },
                timing: timing,
                initialDelay: 3,
                schedule: clock.schedule)
            watchdog.start()
            #expect(clock.live.map(\.delay) == [3])

            // Initial check passes.
            clock.fire()
            #expect(affordance.lostCount == 0)
            #expect(restoredCount == 0)

            // Icon disappears: reported once, still watching.
            affordance.isPresent = false
            watchdog.affordanceMayHaveChanged()
            clock.fire()
            clock.fire()
            #expect(affordance.lostCount == 1)
            #expect(restoredCount == 0)
            #expect(!clock.live.isEmpty)

            // Icon returns: recovery reported once, and watchdog keeps watching for a second loss.
            affordance.isPresent = true
            watchdog.affordanceMayHaveChanged()
            clock.fire()
            clock.fire()
            #expect(affordance.lostCount == 1)
            #expect(restoredCount == 1)
            #expect(!clock.live.isEmpty)

            // Icon disappears again: second loss reported.
            affordance.isPresent = false
            watchdog.affordanceMayHaveChanged()
            clock.fire()
            #expect(affordance.lostCount == 2)
        }

        @Test("An immediate check reports the restore on one timer and still catches the next loss")
        func immediateCheckReportsRestoreAndNextLoss() {
            let affordance = Affordance()
            var restoredCount = 0
            let clock = CheckClock()
            let watchdog = MenuBarAffordanceWatchdog(
                isPresent: { affordance.isPresent },
                onLost: { affordance.lostCount += 1 },
                onRestored: { restoredCount += 1 },
                timing: timing,
                schedule: clock.schedule)
            watchdog.start()
            affordance.isPresent = false
            clock.fire()
            #expect(affordance.lostCount == 1)

            affordance.isPresent = true
            watchdog.checkNow()
            #expect(restoredCount == 1)
            #expect(clock.live.map(\.delay) == [timing.idle])

            affordance.isPresent = false
            clock.fire()
            #expect(affordance.lostCount == 2)
            #expect(clock.live.count == 1)

            watchdog.stop()
            watchdog.checkNow()
            #expect(clock.live.isEmpty)
        }

        @Test("Stopping the watchdog inside onLost or onRestored never re-arms a timer")
        func stopInsideCallbacksDoesNotRearm() {
            let affordance = Affordance()
            let clock = CheckClock()
            var watchdog: MenuBarAffordanceWatchdog?
            watchdog = MenuBarAffordanceWatchdog(
                isPresent: { affordance.isPresent },
                onLost: {
                    affordance.lostCount += 1
                    watchdog?.stop()
                },
                onRestored: {},
                timing: timing,
                schedule: clock.schedule)
            watchdog?.start()
            affordance.isPresent = false
            clock.fire()
            #expect(affordance.lostCount == 1)
            #expect(clock.live.isEmpty)

            var restoredCount = 0
            let restoreClock = CheckClock()
            var restoreWatchdog: MenuBarAffordanceWatchdog?
            restoreWatchdog = MenuBarAffordanceWatchdog(
                isPresent: { affordance.isPresent },
                onLost: {},
                onRestored: {
                    restoredCount += 1
                    restoreWatchdog?.stop()
                },
                timing: timing,
                schedule: restoreClock.schedule)
            restoreWatchdog?.start()
            restoreClock.fire()
            affordance.isPresent = true
            restoreClock.fire()
            #expect(restoredCount == 1)
            #expect(restoreClock.live.isEmpty)
        }

        @Test("Events arriving inside onLost are not suppressed by a stale event-check flag")
        func affordanceChangeInsideOnLostSchedulesEventCheck() {
            let affordance = Affordance()
            let clock = CheckClock()
            var watchdog: MenuBarAffordanceWatchdog?
            watchdog = MenuBarAffordanceWatchdog(
                isPresent: { affordance.isPresent },
                onLost: {
                    affordance.lostCount += 1
                    watchdog?.affordanceMayHaveChanged()
                },
                onRestored: {},
                timing: timing,
                schedule: clock.schedule)
            watchdog?.start()
            affordance.isPresent = false
            clock.fire()
            #expect(affordance.lostCount == 1)
            #expect(clock.scheduled.filter { $0.delay == timing.afterEvent }.count == 2)
        }
    }

    @Suite(
        "Menu-bar placement, Dock notice, recovery, capture resume, and single-instance policies")
    struct MenuBarPresencePolicyTests {
        @Test("MenuBarPlacement requires visible status item taller than 22 pt")
        func placementThreshold() {
            #expect(
                MenuBarPlacement.isPlaced(
                    isVisible: true,
                    buttonWindowFrame: CGRect(x: 800, y: 950, width: 32, height: 33)))
            #expect(
                MenuBarPlacement.isPlaced(
                    isVisible: true,
                    buttonWindowFrame: CGRect(x: 800, y: 950, width: 28, height: 23)))
            #expect(
                !MenuBarPlacement.isPlaced(
                    isVisible: true,
                    buttonWindowFrame: CGRect(x: 800, y: 950, width: 28, height: 22)))
            #expect(
                !MenuBarPlacement.isPlaced(
                    isVisible: true,
                    buttonWindowFrame: CGRect(x: 800, y: 950, width: 0, height: 24)))
            #expect(
                !MenuBarPlacement.isPlaced(
                    isVisible: true,
                    buttonWindowFrame: CGRect(x: 0, y: 0, width: 22, height: 22)))
            #expect(
                !MenuBarPlacement.isPlaced(
                    isVisible: false,
                    buttonWindowFrame: CGRect(x: 800, y: 950, width: 32, height: 33)))
            #expect(!MenuBarPlacement.isPlaced(isVisible: true, buttonWindowFrame: nil))
            #expect(!MenuBarPlacement.isPlaced(isVisible: true, buttonWindowFrame: .null))
            #expect(!MenuBarPlacement.isPlaced(isVisible: true, buttonWindowFrame: .zero))
        }

        @Test("Notice shows once per version and stays suppressed under tests")
        func noticePolicy() {
            #expect(
                MenuBarNoticePolicy.shouldShowNotice(
                    lastShownVersion: nil, currentVersion: "0.13.0", suppressForTests: false))
            #expect(
                !MenuBarNoticePolicy.shouldShowNotice(
                    lastShownVersion: "0.13.0", currentVersion: "0.13.0", suppressForTests: false))
            #expect(
                MenuBarNoticePolicy.shouldShowNotice(
                    lastShownVersion: "0.12.0", currentVersion: "0.13.0", suppressForTests: false))
            #expect(
                !MenuBarNoticePolicy.shouldShowNotice(
                    lastShownVersion: "", currentVersion: nil, suppressForTests: false))
            #expect(
                MenuBarNoticePolicy.shouldShowNotice(
                    lastShownVersion: nil, currentVersion: nil, suppressForTests: false))
            #expect(
                !MenuBarNoticePolicy.shouldShowNotice(
                    lastShownVersion: nil, currentVersion: "0.13.0", suppressForTests: true))
            #expect(
                MenuBarNoticePolicy.shouldOpenPanelOnReopen(
                    inDockFallback: true, hasVisibleWindows: false))
            #expect(
                !MenuBarNoticePolicy.shouldOpenPanelOnReopen(
                    inDockFallback: true, hasVisibleWindows: true))
            #expect(
                MenuBarNoticePolicy.shouldOpenPanelOnReopen(
                    inDockFallback: false, hasVisibleWindows: false))
            #expect(
                !MenuBarNoticePolicy.shouldOpenPanelOnReopen(
                    inDockFallback: false, hasVisibleWindows: true))
        }

        @Test("The monitor restarts after a menu-bar pause unless pasteboard access is denied")
        func monitorRestartPolicy() {
            #expect(
                MenuBarCapturePolicy.shouldRestartMonitorAfterRestore(
                    pausedForMenuBarUnavailable: true, isDeniedByPrivacySettings: false))
            #expect(
                !MenuBarCapturePolicy.shouldRestartMonitorAfterRestore(
                    pausedForMenuBarUnavailable: false, isDeniedByPrivacySettings: false))
            #expect(
                !MenuBarCapturePolicy.shouldRestartMonitorAfterRestore(
                    pausedForMenuBarUnavailable: true, isDeniedByPrivacySettings: true))
        }

        @Test("The Dock menu offers the icon retry only in fallback, which exits if it places")
        func recoveryPolicy() {
            #expect(
                MenuBarRecoveryPolicy.dockMenuCommands(inDockFallback: true) == [.showMenuBarIcon])
            #expect(MenuBarRecoveryPolicy.dockMenuCommands(inDockFallback: false).isEmpty)
            #expect(MenuBarRecoveryPolicy.outcome(placedAfterProbe: true) == .exitFallback)
            #expect(MenuBarRecoveryPolicy.outcome(placedAfterProbe: false) == .returnToDock)
        }

        @Test(
            "SingleInstancePolicy defers only to an older instance so simultaneous launches keep one"
        )
        func singleInstancePolicy() {
            #expect(SingleInstancePolicy.shouldEnforce(environment: [:], arguments: ["Gancho"]))
            #expect(
                !SingleInstancePolicy.shouldEnforce(
                    environment: ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"],
                    arguments: ["Gancho"]))
            #expect(
                !SingleInstancePolicy.shouldEnforce(
                    environment: [:], arguments: ["Gancho", "-use-temp-durable-store"]))
            #expect(
                !SingleInstancePolicy.shouldEnforce(
                    environment: [:], arguments: ["Gancho", "-force-ephemeral-store"]))
            #expect(
                !SingleInstancePolicy.shouldEnforce(
                    environment: [:],
                    arguments: ["Gancho", "-ui-test-defaults-suite", "suite"]))

            let t0 = Date(timeIntervalSinceReferenceDate: 1_000)
            let t1 = Date(timeIntervalSinceReferenceDate: 1_001)
            let candidates = [
                SingleInstancePolicy.RunningInstance(
                    processID: 100, isTerminated: false, launchDate: t0),
                SingleInstancePolicy.RunningInstance(
                    processID: 101, isTerminated: false, isLegacyHelper: true, launchDate: t0),
                SingleInstancePolicy.RunningInstance(
                    processID: 102, isTerminated: true, launchDate: t0),
                SingleInstancePolicy.RunningInstance(
                    processID: 103, isTerminated: false, launchDate: t1)
            ]
            // Symmetric race: newer PID 103 yields to older PID 100; older PID 100 stays.
            #expect(
                SingleInstancePolicy.existingInstance(
                    among: candidates, currentProcessID: 103, currentLaunchDate: t1) == 100)
            #expect(
                SingleInstancePolicy.existingInstance(
                    among: candidates, currentProcessID: 100, currentLaunchDate: t0) == nil)

            // Same-timestamp tie-breaker: higher PID yields to lower PID, never mutually.
            let tied = [
                SingleInstancePolicy.RunningInstance(
                    processID: 200, isTerminated: false, launchDate: t0),
                SingleInstancePolicy.RunningInstance(
                    processID: 205, isTerminated: false, launchDate: t0)
            ]
            #expect(
                SingleInstancePolicy.existingInstance(
                    among: tied, currentProcessID: 205, currentLaunchDate: t0) == 200)
            #expect(
                SingleInstancePolicy.existingInstance(
                    among: tied, currentProcessID: 200, currentLaunchDate: t0) == nil)
        }
    }
#endif
