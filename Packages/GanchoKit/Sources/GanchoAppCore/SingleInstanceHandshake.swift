import Foundation

extension SingleInstancePolicy {
    /// What a new launch does with the incumbent the total order picked.
    public enum Decision: Equatable, Sendable {
        case deferTo(Int32)
        case replace(Int32)
    }

    /// The incumbent's answer to a liveness ping, sent from its main thread.
    public struct Reply: Equatable, Sendable {
        public let nonce: String
        public let processID: Int32
        /// The `CFBundleVersion` the incumbent loaded at launch, not the one on disk.
        public let build: String

        public init(nonce: String, processID: Int32, build: String) {
            self.nonce = nonce
            self.processID = processID
            self.build = build
        }

        /// The distributed-notification object; strings survive the sandbox, `userInfo` does not.
        public var payload: String { "\(nonce)|\(processID)|\(build)" }

        public init?(payload: String) {
            let parts = payload.split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count == 3, !parts[0].isEmpty, let pid = Int32(parts[1]) else {
                return nil
            }
            self.init(nonce: String(parts[0]), processID: pid, build: String(parts[2]))
        }
    }

    /// A ping names the one process that should answer it.
    public static func pingPayload(nonce: String, targetProcessID: Int32) -> String {
        "\(nonce)|\(targetProcessID)"
    }

    /// The nonce to echo if this process is the ping's target.
    public static func nonceToAnswer(pingPayload: String, processID: Int32) -> String? {
        let parts = pingPayload.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, Int32(parts[1]) == processID else {
            return nil
        }
        return String(parts[0])
    }

    /// Whether the kernel no longer has `processID`. On a loaded Mac, LaunchServices
    /// can report a killed app as running for seconds; a process owned by someone
    /// else (`EPERM`) still exists.
    public static func processHasExited(_ processID: Int32) -> Bool {
        kill(processID, 0) == -1 && errno == ESRCH
    }

    /// How long a silent incumbent that has not finished launching is presumed to be starting.
    public static let launchGrace: TimeInterval = 15

    /// A responsive incumbent of an older build is replaced; an equal, newer or
    /// unparseable build is deferred to. A silent incumbent is wedged unless it
    /// is still inside its launch grace, which keeps two simultaneous launches
    /// from killing a peer that has not started answering yet.
    public static func decision(
        incumbent: RunningInstance,
        reply: Reply?,
        currentBuild: String?,
        now: Date,
        launchGrace: TimeInterval = SingleInstancePolicy.launchGrace
    ) -> Decision {
        if let reply {
            return isBuild(reply.build, olderThan: currentBuild)
                ? .replace(incumbent.processID) : .deferTo(incumbent.processID)
        }
        if !incumbent.isFinishedLaunching {
            guard let launchDate = incumbent.launchDate else {
                return .deferTo(incumbent.processID)
            }
            if now.timeIntervalSince(launchDate) < launchGrace {
                return .deferTo(incumbent.processID)
            }
        }
        return .replace(incumbent.processID)
    }

    /// Dotted numeric comparison (`24` < `24.1` < `25`); anything else is never older.
    public static func isBuild(_ build: String, olderThan other: String?) -> Bool {
        guard let lhs = numericComponents(build), let other,
            let rhs = numericComponents(other)
        else { return false }
        for index in 0..<max(lhs.count, rhs.count) {
            let left = index < lhs.count ? lhs[index] : 0
            let right = index < rhs.count ? rhs[index] : 0
            if left != right { return left < right }
        }
        return false
    }

    private static func numericComponents(_ build: String) -> [Int]? {
        let parts = build.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { Int($0) }
        guard !parts.isEmpty, numbers.count == parts.count else { return nil }
        return numbers
    }
}
