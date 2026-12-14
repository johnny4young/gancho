#if os(macOS)
    import ClipboardCore
    import Foundation
    import Observation

    /// The narrow monitor surface required by the macOS capture lifecycle.
    /// Keeping the controller on this capability makes its state and timing
    /// behavior testable without an AppKit pasteboard or a running application.
    @MainActor
    public protocol CaptureMonitoring: AnyObject {
        var preferences: CapturePreferences { get set }
        var status: MonitorStatus { get }
        var pausedForScreenShare: Bool { get set }
        var isIgnoringNextCopy: Bool { get }
        /// Called whenever `status` or `isIgnoringNextCopy` changes.
        var onStateChange: (() -> Void)? { get set }

        func start()
        func stop()
        func ignoreNextCopy()
    }

    extension MacPasteboardMonitor: CaptureMonitoring {}

    /// Owns the macOS capture lifecycle that the application facade presents:
    /// monitor start/stop, observable status mirroring, persisted preferences,
    /// private-mode toggling, one-shot ignore, and screen-share auto-pause.
    ///
    /// The monitor continues to own pasteboard reads and privacy vetoes. This
    /// controller only coordinates its lifecycle and never handles clip content.
    /// Explicit main-actor isolation preserves the app target's former execution
    /// context when this behavior lived directly in `AppModel`.
    @Observable
    @MainActor
    public final class CaptureLifecycleController {
        public private(set) var status: MonitorStatus
        /// The one-shot skip is armed and no copy has consumed it yet.
        public private(set) var ignoresNextCopy = false
        /// The app sharing the screen while capture is paused for it.
        public private(set) var sharingAppName: String?
        /// Counts shares, so a choice made during one never carries to the next.
        public private(set) var screenShareSession = 0

        public var preferences: CapturePreferences {
            didSet {
                // The observed property re-enters `didSet` on the stamp below;
                // the outer call finishes the work once.
                guard !isStamping else { return }
                if preferences.isPrivateModePaused != oldValue.isPrivateModePaused {
                    isStamping = true
                    preferences = stamped(preferences)
                    isStamping = false
                }
                monitor.preferences = preferences
                onPreferencesChanged(preferences)
                // The TRANSITION, not the current value: every Settings toggle
                // lands in this didSet, and work that tears down in-flight
                // state must not run again each time Private Mode merely
                // happens to be on.
                if preferences.isPrivateModePaused, !oldValue.isPrivateModePaused {
                    onPrivateModeEngaged()
                }
                armPrivateModeDeadline()
            }
        }

        public var autoPauseOnScreenShare: Bool {
            didSet {
                onAutoPauseChanged(autoPauseOnScreenShare)
                if isActive { refreshScreenSharePause() }
            }
        }

        @ObservationIgnored private let monitor: any CaptureMonitoring
        @ObservationIgnored private let screenShareApp: @MainActor () -> String?
        @ObservationIgnored private let onPreferencesChanged:
            @MainActor (CapturePreferences) -> Void
        /// Fired only as Private Mode goes off → on, for work that tears down
        /// what is already in flight. `onPreferencesChanged` fires on every
        /// save and is the wrong place for it.
        @ObservationIgnored private let onPrivateModeEngaged: @MainActor () -> Void
        @ObservationIgnored private let onAutoPauseChanged: @MainActor (Bool) -> Void
        @ObservationIgnored private var isStamping = false
        @ObservationIgnored private let now: @MainActor () -> Date
        /// How long a new Private Mode lasts; nil keeps it on until turned off.
        @ObservationIgnored private let privateModeDuration: @MainActor () -> TimeInterval?
        @ObservationIgnored private let observeRunningApplications:
            @MainActor (@escaping @MainActor @Sendable () -> Void) -> AnyObject
        @ObservationIgnored private let firstScreenShareCheckDelay: Duration
        @ObservationIgnored private let screenShareRecheckDelays: [Duration]
        @ObservationIgnored private var isActive = false
        @ObservationIgnored private var runningApplicationsObservation: AnyObject?
        @ObservationIgnored private var firstScreenShareCheck: Task<Void, Never>?
        @ObservationIgnored private var screenShareRecheck: Task<Void, Never>?
        @ObservationIgnored private var privateModeDeadline: DispatchSourceTimer?

        public init(
            monitor: any CaptureMonitoring,
            preferences: CapturePreferences,
            autoPauseOnScreenShare: Bool,
            screenShareApp: @escaping @MainActor () -> String?,
            onPreferencesChanged: @escaping @MainActor (CapturePreferences) -> Void = { _ in },
            onPrivateModeEngaged: @escaping @MainActor () -> Void = {},
            onAutoPauseChanged: @escaping @MainActor (Bool) -> Void = { _ in },
            now: @escaping @MainActor () -> Date = { Date() },
            privateModeDuration: @escaping @MainActor () -> TimeInterval? = { 3_600 },
            observeRunningApplications:
                @escaping @MainActor (@escaping @MainActor @Sendable () -> Void) -> AnyObject =
                ScreenShareDetector.observeRunningApplications,
            firstScreenShareCheckDelay: Duration = .seconds(3),
            screenShareRecheckDelays: [Duration] = [.seconds(1), .seconds(2)]
        ) {
            self.monitor = monitor
            self.preferences = preferences
            self.autoPauseOnScreenShare = autoPauseOnScreenShare
            self.screenShareApp = screenShareApp
            self.onPreferencesChanged = onPreferencesChanged
            self.onPrivateModeEngaged = onPrivateModeEngaged
            self.onAutoPauseChanged = onAutoPauseChanged
            self.now = now
            self.privateModeDuration = privateModeDuration
            self.observeRunningApplications = observeRunningApplications
            self.firstScreenShareCheckDelay = firstScreenShareCheckDelay
            self.screenShareRecheckDelays = screenShareRecheckDelays
            status = monitor.status
            monitor.preferences = preferences
            // Reached from inside the monitor's turn, so it only mirrors.
            monitor.onStateChange = { [weak self] in self?.mirrorMonitor() }
        }

        /// Starts capture and follows it by events instead of timers: monitor
        /// transitions, running-app changes, and one wall-clock timer for the
        /// Private Mode deadline. The first screen-share check still waits
        /// three seconds, preserving launch timing; a share that starts after
        /// that is caught by the app change that starts it.
        public func activate() {
            stopFollowing()
            isActive = true
            // A deadline that passed while the app was closed ends Private Mode
            // before the first capture turn.
            expirePrivateModeIfDue()
            monitor.start()
            refreshStatus()
            armPrivateModeDeadline()
            runningApplicationsObservation = observeRunningApplications { [weak self] in
                // A change delivered after `deactivate()` is stale.
                guard let self, isActive else { return }
                refreshScreenSharePause()
                recheckScreenShareAfterChange()
            }
            let delay = firstScreenShareCheckDelay
            firstScreenShareCheck = Task { @MainActor [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                self?.refreshScreenSharePause()
            }
        }

        public func deactivate() {
            stopFollowing()
            monitor.stop()
            refreshStatus()
        }

        public func startCapture() {
            monitor.start()
            refreshStatus()
        }

        public func stopCapture() {
            monitor.stop()
            refreshStatus()
        }

        public func toggleCapture() {
            if monitor.status == .running || monitor.status == .waitingForSystemConsent {
                monitor.stop()
            } else {
                monitor.start()
            }
            refreshStatus()
        }

        public func togglePrivateMode() {
            preferences.isPrivateModePaused.toggle()
        }

        public func ignoreNextCopy() {
            monitor.ignoreNextCopy()
            ignoresNextCopy = monitor.isIgnoringNextCopy
        }

        /// Counts one copy made while Private Mode is on. The monitor reports
        /// it from the change count and the type list; its content is never read.
        public func notePrivateModeCopy() {
            guard preferences.isPrivateModePaused else { return }
            preferences.privateModeSkippedCopies += 1
        }

        /// A new auto-off choice applies to the Private Mode already on: the
        /// deadline moves to its start plus the new duration.
        public func privateModeDurationChanged() {
            guard preferences.isPrivateModePaused, let start = preferences.privateModeStartedAt
            else { return }
            preferences.privateModeEndsAt = privateModeDuration().map {
                start.addingTimeInterval($0)
            }
            expirePrivateModeIfDue()
        }

        /// Turns Private Mode off once its deadline passes.
        func expirePrivateModeIfDue() {
            guard preferences.isPrivateModePaused, let end = preferences.privateModeEndsAt,
                now() >= end
            else { return }
            preferences.isPrivateModePaused = false
        }

        /// A Private Mode that just turned on starts its clock and count; one
        /// that turned off forgets them.
        private func stamped(_ preferences: CapturePreferences) -> CapturePreferences {
            var stamped = preferences
            let engaged = preferences.isPrivateModePaused
            let start = now()
            stamped.privateModeStartedAt = engaged ? start : nil
            stamped.privateModeEndsAt =
                engaged ? privateModeDuration().map { start.addingTimeInterval($0) } : nil
            stamped.privateModeSkippedCopies = 0
            return stamped
        }

        func refreshStatus() {
            expirePrivateModeIfDue()
            mirrorMonitor()
        }

        private func mirrorMonitor() {
            let current = monitor.status
            if status != current { status = current }
            let ignoring = monitor.isIgnoringNextCopy
            if ignoresNextCopy != ignoring { ignoresNextCopy = ignoring }
        }

        /// Applies the screen-share decision without touching pasteboard content.
        /// The monitor's next polling turn maps this flag to its public status.
        func refreshScreenSharePause() {
            let app = autoPauseOnScreenShare ? screenShareApp() : nil
            if sharingAppName == nil, app != nil { screenShareSession += 1 }
            if sharingAppName != app { sharingAppName = app }
            if monitor.pausedForScreenShare != (app != nil) {
                monitor.pausedForScreenShare = app != nil
            }
        }

        /// Wall-clock time keeps counting while the Mac sleeps, so a deadline
        /// that passed during sleep fires on wake.
        private func armPrivateModeDeadline() {
            privateModeDeadline?.cancel()
            privateModeDeadline = nil
            guard isActive, preferences.isPrivateModePaused,
                let end = preferences.privateModeEndsAt
            else { return }
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(
                wallDeadline: .now() + max(0, end.timeIntervalSince(now())),
                leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.expirePrivateModeIfDue()
                    // Ending Private Mode disarms through `preferences`; an early
                    // wake re-arms for the rest.
                    self?.armPrivateModeDeadline()
                }
            }
            timer.resume()
            privateModeDeadline = timer
        }

        /// A helper's name can reach the running-app list a moment after the
        /// change that announced it, so a change is checked again one and three
        /// seconds later, the bound the old three-second poll gave.
        private func recheckScreenShareAfterChange() {
            screenShareRecheck?.cancel()
            let delays = screenShareRecheckDelays
            screenShareRecheck = Task { @MainActor [weak self] in
                for delay in delays {
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled, let self, isActive else { return }
                    refreshScreenSharePause()
                }
            }
        }

        private func stopFollowing() {
            isActive = false
            privateModeDeadline?.cancel()
            privateModeDeadline = nil
            runningApplicationsObservation = nil
            firstScreenShareCheck?.cancel()
            firstScreenShareCheck = nil
            screenShareRecheck?.cancel()
            screenShareRecheck = nil
        }
    }
#endif
