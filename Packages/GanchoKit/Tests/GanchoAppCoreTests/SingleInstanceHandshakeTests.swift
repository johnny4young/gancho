import Foundation
import Testing

@testable import GanchoAppCore

@Suite("Single-instance handshake — defer to a healthy copy, replace a stale or wedged one")
struct SingleInstanceHandshakeTests {
    private let t0 = Date(timeIntervalSinceReferenceDate: 1_000)

    private func incumbent(
        pid: Int32 = 100, launchedAt: Date? = nil, finished: Bool = true
    ) -> SingleInstancePolicy.RunningInstance {
        SingleInstancePolicy.RunningInstance(
            processID: pid, isTerminated: false, launchDate: launchedAt ?? t0,
            isFinishedLaunching: finished)
    }

    private func reply(build: String, pid: Int32 = 100) -> SingleInstancePolicy.Reply {
        SingleInstancePolicy.Reply(nonce: "n", processID: pid, build: build)
    }

    @Test("A responsive incumbent of an older build is replaced")
    func olderBuildIsReplaced() {
        #expect(
            SingleInstancePolicy.decision(
                incumbent: incumbent(), reply: reply(build: "23"), currentBuild: "24",
                now: t0.addingTimeInterval(60)) == .replace(100))
    }

    @Test("A responsive incumbent of the same, a newer or an unknown build is deferred to")
    func sameOrNewerBuildIsDeferredTo() {
        for (theirs, ours) in [
            ("24", "24"), ("25", "24"), ("24.1", "24"), ("dev", "24"), ("24", nil)
        ] {
            #expect(
                SingleInstancePolicy.decision(
                    incumbent: incumbent(), reply: reply(build: theirs), currentBuild: ours,
                    now: t0.addingTimeInterval(60)) == .deferTo(100),
                "incumbent \(theirs) vs current \(ours ?? "nil")")
        }
    }

    @Test("A silent incumbent still launching inside the grace is deferred to")
    func silentLaunchingIncumbentIsDeferredTo() {
        let launching = incumbent(finished: false)
        let justInside = t0.addingTimeInterval(SingleInstancePolicy.launchGrace - 0.1)
        #expect(
            SingleInstancePolicy.decision(
                incumbent: launching, reply: nil, currentBuild: "24", now: justInside)
                == .deferTo(100))
        #expect(
            SingleInstancePolicy.decision(
                incumbent: SingleInstancePolicy.RunningInstance(
                    processID: 100, isTerminated: false, launchDate: nil,
                    isFinishedLaunching: false),
                reply: nil, currentBuild: "24", now: justInside) == .deferTo(100))
    }

    @Test("A silent incumbent past the grace or already launched is wedged and replaced")
    func silentIncumbentIsReplaced() {
        let atGrace = t0.addingTimeInterval(SingleInstancePolicy.launchGrace)
        #expect(
            SingleInstancePolicy.decision(
                incumbent: incumbent(finished: false), reply: nil, currentBuild: "24",
                now: atGrace) == .replace(100))
        #expect(
            SingleInstancePolicy.decision(
                incumbent: incumbent(finished: true), reply: nil, currentBuild: "24",
                now: t0.addingTimeInterval(1)) == .replace(100))
    }

    @Test("Builds compare as dotted numbers, never older when either side is not numeric")
    func buildComparison() {
        #expect(SingleInstancePolicy.isBuild("23", olderThan: "24"))
        #expect(SingleInstancePolicy.isBuild("24", olderThan: "24.1"))
        #expect(SingleInstancePolicy.isBuild("9", olderThan: "10"))
        #expect(!SingleInstancePolicy.isBuild("24.0", olderThan: "24"))
        #expect(!SingleInstancePolicy.isBuild("24", olderThan: "24"))
        #expect(!SingleInstancePolicy.isBuild("25", olderThan: "24"))
        #expect(!SingleInstancePolicy.isBuild("", olderThan: "24"))
        #expect(!SingleInstancePolicy.isBuild("24", olderThan: "24b"))
        #expect(!SingleInstancePolicy.isBuild("24..1", olderThan: "25"))
        #expect(!SingleInstancePolicy.isBuild("23", olderThan: nil))
    }

    @Test("Ping and reply payloads round-trip and reject foreign or malformed objects")
    func payloads() {
        let ping = SingleInstancePolicy.pingPayload(nonce: "abc", targetProcessID: 100)
        #expect(SingleInstancePolicy.nonceToAnswer(pingPayload: ping, processID: 100) == "abc")
        #expect(SingleInstancePolicy.nonceToAnswer(pingPayload: ping, processID: 101) == nil)
        #expect(SingleInstancePolicy.nonceToAnswer(pingPayload: "|100", processID: 100) == nil)
        #expect(SingleInstancePolicy.nonceToAnswer(pingPayload: "abc", processID: 100) == nil)

        let original = SingleInstancePolicy.Reply(nonce: "abc", processID: 100, build: "24")
        #expect(SingleInstancePolicy.Reply(payload: original.payload) == original)
        #expect(SingleInstancePolicy.Reply(payload: "abc|x|24") == nil)
        #expect(SingleInstancePolicy.Reply(payload: "abc|100") == nil)
        #expect(SingleInstancePolicy.Reply(payload: "|100|24") == nil)
    }

    #if os(macOS)
        @Test("A process counts as exited only once the kernel no longer has it")
        func processExitIsReadFromTheKernel() throws {
            #expect(!SingleInstancePolicy.processHasExited(getpid()))
            // launchd exists but is not ours: EPERM, not ESRCH.
            #expect(!SingleInstancePolicy.processHasExited(1))

            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/bin/sleep")
            child.arguments = ["30"]
            try child.run()
            let pid = child.processIdentifier
            #expect(!SingleInstancePolicy.processHasExited(pid))

            kill(pid, SIGKILL)
            child.waitUntilExit()
            #expect(SingleInstancePolicy.processHasExited(pid))
        }
    #endif

    /// Two launches race a wedged copy: both replace it, then the total order
    /// leaves the older launch running and the younger one deferring to it.
    @Test("Re-evaluating after a replace leaves exactly one of two simultaneous launches")
    func simultaneousLaunchesAfterReplaceKeepOne() {
        let wedged = incumbent(pid: 100, launchedAt: t0)
        let firstLaunch = t0.addingTimeInterval(60)
        let first = SingleInstancePolicy.RunningInstance(
            processID: 200, isTerminated: false, launchDate: firstLaunch,
            isFinishedLaunching: false)
        let second = SingleInstancePolicy.RunningInstance(
            processID: 300, isTerminated: false, launchDate: firstLaunch,
            isFinishedLaunching: false)
        let now = firstLaunch.addingTimeInterval(3)

        for launch in [first, second] {
            let picked = SingleInstancePolicy.existingInstance(
                among: [wedged, first, second], currentProcessID: launch.processID,
                currentLaunchDate: launch.launchDate)
            #expect(picked == 100)
            #expect(
                SingleInstancePolicy.decision(
                    incumbent: wedged, reply: nil, currentBuild: "24", now: now)
                    == .replace(100))
        }

        let survivors = [first, second]
        #expect(
            SingleInstancePolicy.existingInstance(
                among: survivors, currentProcessID: 200, currentLaunchDate: firstLaunch) == nil)
        let secondsIncumbent = SingleInstancePolicy.existingInstance(
            among: survivors, currentProcessID: 300, currentLaunchDate: firstLaunch)
        #expect(secondsIncumbent == 200)
        #expect(
            SingleInstancePolicy.decision(
                incumbent: first, reply: nil, currentBuild: "24", now: now) == .deferTo(200))
    }
}
