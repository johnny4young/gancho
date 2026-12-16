import CoreGraphics
import Foundation

/// Pure status-item placement and Dock-fallback policies shared by the macOS app
/// and package unit tests.
public enum MenuBarPlacement {
    /// Legacy AppKit status-bar thickness kept by an unhosted item whose icon
    /// Control Center never placed into a real menu bar.
    public static let unhostedItemHeight: CGFloat = 22

    /// Hosted menu bars on macOS 11+ are taller than 22 pt on every display.
    public static func isPlaced(isVisible: Bool, buttonWindowFrame: CGRect?) -> Bool {
        guard isVisible, let frame = buttonWindowFrame, !frame.isNull, !frame.isEmpty else {
            return false
        }
        return frame.height > unhostedItemHeight + 0.5
    }
}

/// Pure rules for the Dock-fallback notice and Dock-click reopen behavior.
public enum MenuBarNoticePolicy {
    /// The modal alert shows once per app version; Dock fallback itself always activates.
    public static func shouldShowNotice(
        lastShownVersion: String?,
        currentVersion: String?,
        suppressForTests: Bool
    ) -> Bool {
        guard !suppressForTests else { return false }
        let versionKey = currentVersion ?? ""
        return lastShownVersion != versionKey
    }

    /// Reopening from the Dock or app icon surfaces the panel whenever Gancho
    /// has no visible window, whether in Dock fallback or normal Dock mode.
    public static func shouldOpenPanelOnReopen(
        inDockFallback: Bool,
        hasVisibleWindows: Bool
    ) -> Bool {
        !hasVisibleWindows
    }
}

/// Pure rules for restarting capture after the menu-bar icon returns.
public enum MenuBarCapturePolicy {
    /// The pause stopped the monitor, so it must restart even while Private Mode
    /// or a screen share is on: the monitor's own turn keeps those pauses in force.
    public static func shouldRestartMonitorAfterRestore(
        pausedForMenuBarUnavailable: Bool,
        isDeniedByPrivacySettings: Bool
    ) -> Bool {
        pausedForMenuBarUnavailable && !isDeniedByPrivacySettings
    }
}

/// Pure rules for the manual way out of Dock fallback, for when Control Center
/// does not host the icon again on its own.
public enum MenuBarRecoveryPolicy {
    public enum DockCommand: Equatable, Sendable {
        case showMenuBarIcon
    }

    public enum ProbeOutcome: Equatable, Sendable {
        case exitFallback
        case returnToDock
    }

    public static func dockMenuCommands(inDockFallback: Bool) -> [DockCommand] {
        inDockFallback ? [.showMenuBarIcon] : []
    }

    public static func outcome(placedAfterProbe: Bool) -> ProbeOutcome {
        placedAfterProbe ? .exitFallback : .returnToDock
    }
}

/// Single-instance rules: a duplicate normal launch compares itself with the
/// oldest running copy, defers to it if it is healthy and current, and replaces
/// it if it is wedged or an older build. Test hosts are exempt.
public enum SingleInstancePolicy {
    public struct RunningInstance: Equatable, Sendable {
        public let processID: Int32
        public let isTerminated: Bool
        public let isLegacyHelper: Bool
        public let launchDate: Date?
        public let isFinishedLaunching: Bool

        public init(
            processID: Int32,
            isTerminated: Bool,
            isLegacyHelper: Bool = false,
            launchDate: Date? = nil,
            isFinishedLaunching: Bool = true
        ) {
            self.processID = processID
            self.isTerminated = isTerminated
            self.isLegacyHelper = isLegacyHelper
            self.launchDate = launchDate
            self.isFinishedLaunching = isFinishedLaunching
        }
    }

    public static func shouldEnforce(
        environment: [String: String],
        arguments: [String]
    ) -> Bool {
        if environment["XCTestConfigurationFilePath"] != nil { return false }
        let testFlags: Set<String> = [
            "-use-temp-durable-store",
            "-force-ephemeral-store",
            "-ui-test-defaults-suite"
        ]
        return !arguments.contains(where: testFlags.contains)
    }

    /// Returns an older active instance to defer to, using a strict total order
    /// (earlier `launchDate`, breaking ties by smaller `processID`) so two
    /// simultaneous launches never both exit.
    public static func existingInstance(
        among candidates: [RunningInstance],
        currentProcessID: Int32,
        currentLaunchDate: Date? = nil
    ) -> Int32? {
        let older = candidates.filter { candidate in
            guard candidate.processID != currentProcessID,
                !candidate.isTerminated,
                !candidate.isLegacyHelper
            else { return false }
            return isOlder(
                candidate,
                thanProcessID: currentProcessID,
                launchDate: currentLaunchDate)
        }
        return older.min { lhs, rhs in
            isOlder(lhs, thanProcessID: rhs.processID, launchDate: rhs.launchDate)
        }?.processID
    }

    private static func isOlder(
        _ candidate: RunningInstance,
        thanProcessID otherProcessID: Int32,
        launchDate otherLaunchDate: Date?
    ) -> Bool {
        if let candidateDate = candidate.launchDate, let otherDate = otherLaunchDate,
            candidateDate != otherDate
        {
            return candidateDate < otherDate
        }
        return candidate.processID < otherProcessID
    }
}
