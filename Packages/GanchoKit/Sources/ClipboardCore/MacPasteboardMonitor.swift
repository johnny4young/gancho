#if os(macOS)
    import AppKit
    import Foundation
    import GanchoKit

    /// What the monitor is doing right now — surfaced so Settings and the
    /// Privacy Center can tell the user WHY capture is not running.
    public enum MonitorStatus: Sendable, Equatable {
        case stopped
        case running
        /// Private mode — user-requested pause (`CapturePreferences`).
        case pausedByUser
        /// Screen locked; resumes alone on unlock.
        case pausedByScreenLock
        /// A screen share was detected (auto-pause); resumes when it ends.
        case pausedByScreenShare
        /// OS pasteboard permission is Deny: reads return nil, so polling
        /// would burn CPU for nothing. The user must change the permission
        /// in System Settings (deep-linked from the Privacy Center).
        case deniedByPrivacySettings
        /// Capture is running, but a pasteboard read under `.ask` is stalled
        /// waiting for macOS clipboard consent.
        case waitingForSystemConsent
    }

    /// Polls `changeCount` with adaptive backoff, vetoes sensitive `types`
    /// before reading, and runs full payload reads off the main actor.
    ///
    /// Rapid changes coalesce without stacking reads: under `.allowed`, a newer
    /// change cancels the in-flight read (`dropReads()`); under `.ask`, it waits
    /// in a single slot (`queuedRead`) while macOS consent is pending.
    @MainActor
    public final class MacPasteboardMonitor: PasteboardObserving {
        /// Private marker type for Gancho's own pasteboard writes.
        /// Nonisolated: an immutable constant the (nonisolated) paste-back
        /// writer also stamps onto every write.
        nonisolated public static let selfWriteMarker = NSPasteboard.PasteboardType(
            SensitivePasteboardTypes.selfWrite)

        public var onCapture: ((PasteboardCapture) -> Void)?

        /// Fires when a pasteboard change is deliberately NOT captured.
        /// Reason + time only — never content (Privacy Center counters).
        public var onIgnore: ((CaptureIgnoreReason) -> Void)?

        /// Fires once per copy made while Private Mode is on, seen from the
        /// change count and the type list only; the content is never read.
        public var onPrivateModeCopy: (() -> Void)?

        /// Scheduling knobs; replaceable in tests and Settings experiments.
        public var policy: AdaptivePollingPolicy

        /// Source apps whose copies are vetoed before any read.
        public var denylist = SourceAppDenylist()

        /// User capture knobs. Entering private mode pauses and drops a read
        /// already in flight; leaving it resynchronizes so nothing copied
        /// while paused is captured.
        public var preferences: CapturePreferences {
            didSet {
                guard preferences.isPrivateModePaused != oldValue.isPrivateModePaused else {
                    return
                }
                if preferences.isPrivateModePaused {
                    beginPause()
                } else {
                    discardChangesWhilePaused()
                }
            }
        }

        /// Counts pauses (Private Mode or a screen share) as they start, so a
        /// save queued before one can tell it must be dropped.
        public private(set) var pausesStarted = 0

        /// Fires when `status` or `isIgnoringNextCopy` changes, so an owner can
        /// mirror them without polling.
        public var onStateChange: (() -> Void)?

        public private(set) var status: MonitorStatus = .stopped {
            didSet { if status != oldValue { onStateChange?() } }
        }

        /// Set by the app layer while a screen share is detected. Pauses
        /// capture exactly like private mode (including the no-backfill
        /// resync on resume).
        public var pausedForScreenShare = false {
            didSet {
                guard pausedForScreenShare != oldValue else { return }
                if pausedForScreenShare {
                    beginPause()
                } else if !preferences.isPrivateModePaused {
                    // A share can start and end between turns; Private Mode resyncs when it ends.
                    discardChangesWhilePaused()
                }
            }
        }

        /// When the monitor last read pasteboard CONTENT (the Privacy
        /// Center surfaces this so users can audit read behavior).
        public private(set) var lastContentReadAt: Date?

        private final class NotificationObserverToken: @unchecked Sendable {
            private let center: NotificationCenter
            private let token: any NSObjectProtocol

            init(center: NotificationCenter, token: any NSObjectProtocol) {
                self.center = center
                self.token = token
            }

            deinit {
                center.removeObserver(token)
            }
        }

        private let reader: any PasteboardReading
        private let activity: any UserActivitySource
        private let accessPolicy: any PasteboardAccessPolicy
        private let consentWaitThreshold: Duration
        private let frontmostApp: () -> String?
        private var pollTask: Task<Void, Never>?
        private var activationObserver: NotificationObserverToken?
        private var pendingRead: Task<Void, Never>?
        private struct PendingReadRequest {
            let change: PasteboardCapture.ChangeStamp
            let isFromUniversalClipboard: Bool
            let sourceApp: String?
        }

        private var pendingReadID: UUID?
        /// Latest copy made while a consent prompt blocks the read before it.
        private var queuedRead: PendingReadRequest?
        private var consentWaitTask: Task<Void, Never>?
        private var isWaitingForSystemConsent = false
        private var lastChangeCount: Int
        /// True while paused (lock, private mode or a share); the first turn after
        /// resuming discards whatever happened to the pasteboard meanwhile.
        private var wasPaused = false
        /// Armed by `ignoreNextCopy()`; consumed by the next change.
        private var ignoreNextChange = false {
            didSet { if ignoreNextChange != oldValue { onStateChange?() } }
        }
        /// When the last change was seen; drives the post-change poll burst.
        private var lastChangeSeenAt: ContinuousClock.Instant?

        public init(
            reader: any PasteboardReading = NSPasteboardReader(),
            activity: any UserActivitySource = SystemUserActivitySource(),
            accessPolicy: any PasteboardAccessPolicy = SystemPasteboardAccessPolicy(),
            policy: AdaptivePollingPolicy = AdaptivePollingPolicy(),
            preferences: CapturePreferences = CapturePreferences(),
            consentWaitThreshold: Duration = .milliseconds(400),
            frontmostApp: @escaping () -> String? = {
                NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            }
        ) {
            self.reader = reader
            self.activity = activity
            self.accessPolicy = accessPolicy
            self.policy = policy
            self.preferences = preferences
            self.consentWaitThreshold = consentWaitThreshold
            self.frontmostApp = frontmostApp
            // Start from the current count: history begins at launch, by design.
            lastChangeCount = reader.currentChangeCount()
        }

        /// Arms a one-shot skip: the next pasteboard change is discarded
        /// without reading. Exposed in the menu bar and via shortcut so the
        /// user can copy something sensitive with capture running.
        public func ignoreNextCopy() {
            ignoreNextChange = true
        }

        /// True from `ignoreNextCopy()` until the next change is discarded.
        public var isIgnoringNextCopy: Bool { ignoreNextChange }

        /// Current OS pasteboard-privacy verdict from this monitor's policy.
        public var currentAccessVerdict: PasteboardAccessVerdict {
            accessPolicy.currentVerdict()
        }

        public func start() {
            guard pollTask == nil else { return }
            // Under Deny, reads silently return nil — surface the state instead of polling.
            guard accessPolicy.currentVerdict() != .denied else {
                status = .deniedByPrivacySettings
                return
            }
            // A copy made while capture was stopped is not history: resync
            // without reading, exactly like a pause.
            lastChangeCount = reader.currentChangeCount()
            lastChangeSeenAt = nil
            status = .running
            pollTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    let interval = self.tick()
                    // Tolerance lets the system coalesce this wakeup with others.
                    try? await Task.sleep(for: interval, tolerance: interval / 10)
                }
            }
        }

        public func stop() {
            pollTask?.cancel()
            pollTask = nil
            dropReads()
            status = .stopped
        }

        /// Retries denied capture each time the app becomes active, so access
        /// granted in System Settings resumes it with no window open and no poll.
        public func recheckAccessOnActivation(
            center: NotificationCenter = .default,
            allowed: @escaping @MainActor () -> Bool = { true }
        ) {
            activationObserver = nil
            let token = center.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.status == .deniedByPrivacySettings, allowed() else {
                        return
                    }
                    self.recheckAccess()
                }
            }
            activationObserver = NotificationObserverToken(center: center, token: token)
        }

        /// Re-evaluates the OS pasteboard permission (e.g. after the user
        /// visits System Settings from the Privacy Center). Restarts only a
        /// monitor the denial stopped, never one stopped on purpose.
        public func recheckAccess() {
            guard status != .stopped else { return }
            let verdict = accessPolicy.currentVerdict()
            if verdict == .denied {
                // Keeps polling, if it was, so capture still returns by itself.
                pauseForDenial()
            } else if status == .deniedByPrivacySettings {
                // Stopped by the denial, or still polling after a mid-run one.
                if pollTask == nil { start() } else { resumeAfterDenial() }
            } else if verdict == .allowed {
                clearConsentWait()
            }
        }

        /// One scheduler turn: resolve the mode, poll unless paused, return
        /// how long to sleep. Internal so tests can drive turns directly.
        func tick() -> Duration {
            let mode = policy.mode(
                secondsSinceLastUserInput: activity.secondsSinceLastUserInput(),
                isScreenLocked: activity.isScreenLocked())

            if preferences.isPrivateModePaused {
                status = .pausedByUser
                notePrivateModeCopy()
                wasPaused = true
                return policy.interval(for: .paused)
            }
            if pausedForScreenShare {
                status = .pausedByScreenShare
                wasPaused = true
                return policy.interval(for: .paused)
            }
            if mode == .paused {
                status = .pausedByScreenLock
                wasPaused = true
                return policy.interval(for: .paused)
            }

            if wasPaused {
                // Privacy rule: whatever landed on the pasteboard while we
                // were paused is NOT history. Resync without reading.
                discardChangesWhilePaused()
            }
            if status != .running, status != .waitingForSystemConsent {
                guard accessPolicy.currentVerdict() != .denied else {
                    status = .deniedByPrivacySettings
                    return policy.interval(for: .paused)
                }
                if status == .deniedByPrivacySettings { resumeAfterDenial() }
            }
            status = isWaitingForSystemConsent ? .waitingForSystemConsent : .running
            pollOnce()
            // Only double-copy merging needs a second copy seen on its own.
            guard preferences.mergeDoubleCopies, let lastChangeSeenAt else {
                return policy.interval(for: mode)
            }
            return policy.interval(
                for: mode, sinceLastChange: ContinuousClock.now - lastChangeSeenAt)
        }

        /// Detect → vetoes (all metadata-only, all BEFORE any read) →
        /// schedule the off-main read. Internal for tests.
        func pollOnce() {
            let count = reader.currentChangeCount()
            guard count != lastChangeCount else { return }
            let stamp = PasteboardCapture.ChangeStamp(count: count, observedAt: Date())
            lastChangeCount = count
            lastChangeSeenAt = .now

            let types = reader.currentTypes()
            // Never re-capture our own writes. Checked before the one-shot skip
            // so a paste from Gancho cannot spend it on the user's behalf.
            guard !types.contains(Self.selfWriteMarker.rawValue) else { return }

            // One-shot user skip ("ignore next copy").
            if ignoreNextChange {
                ignoreNextChange = false
                onIgnore?(.userIgnoredNext)
                return
            }

            // Never store password-manager/transient/auto-generated content.
            // Metadata only: runs BEFORE any read.
            guard SensitivePasteboardTypes.captureVeto.isDisjoint(with: types) else {
                onIgnore?(.sensitiveType)
                return
            }

            // Source-app denylist (password managers, banking) — metadata.
            let sourceAppBundleID = frontmostApp()
            guard !denylist.contains(sourceAppBundleID) else {
                onIgnore?(.denylistedApp)
                return
            }

            // Preference pre-filter: image-only / file-only changes the user
            // opted out of are skipped before any content read.
            let hasText =
                types.contains("public.utf8-plain-text") || types.contains("public.url")
            let isImageOnly =
                !hasText
                && !types.isDisjoint(with: [
                    "public.png", "public.tiff", "public.jpeg", "public.heic"
                ])
            let isFileOnly = !hasText && types.contains("public.file-url")
            if (isImageOnly && !preferences.captureImages)
                || (isFileOnly && !preferences.captureFileReferences)
            {
                onIgnore?(.preferenceFiltered)
                return
            }

            scheduleRead(
                change: stamp,
                isFromUniversalClipboard: types.contains(
                    SensitivePasteboardTypes.remoteClipboard),
                sourceAppBundleID: sourceAppBundleID)
        }

        /// Awaits the in-flight content read, if any. Internal for tests.
        func drainPendingRead() async {
            await pendingRead?.value
        }

        /// Metadata only: a changed count, minus Gancho's own paste-backs.
        private func notePrivateModeCopy() {
            let count = reader.currentChangeCount()
            guard count != lastChangeCount else { return }
            lastChangeCount = count
            guard !reader.currentTypes().contains(Self.selfWriteMarker.rawValue) else { return }
            onPrivateModeCopy?()
        }

        /// Drops the read now rather than on the next turn (`status` still
        /// follows then) and counts the pause; the cancelled task stays so
        /// `drainPendingRead()` waits.
        private func beginPause() {
            dropReads()
            pausesStarted += 1
        }

        private func dropReads() {
            pendingRead?.cancel()
            queuedRead = nil
            clearConsentWait()
        }

        /// Denied while running: reads nothing until access comes back.
        private func pauseForDenial() {
            dropReads()
            status = .deniedByPrivacySettings
        }

        private func resumeAfterDenial() {
            discardChangesWhilePaused()
            status = .running
        }

        /// Forgets pasteboard changes that happened while capture was paused
        /// (private mode, a screen share or screen lock) — metadata-only,
        /// nothing is read.
        private func discardChangesWhilePaused() {
            lastChangeCount = reader.currentChangeCount()
            wasPaused = false
        }

        /// Replaces any in-flight read: the pasteboard only exposes its latest
        /// content, so an unfinished read for a superseded change would return
        /// the NEW bytes under the OLD change's metadata. Coalescing also caps
        /// memory under copy bursts (no read-task chain can build up).
        private func scheduleRead(
            change: PasteboardCapture.ChangeStamp, isFromUniversalClipboard: Bool,
            sourceAppBundleID: String?
        ) {
            let verdict = accessPolicy.currentVerdict()
            guard verdict != .denied else {
                pauseForDenial()
                return
            }
            let request = PendingReadRequest(
                change: change,
                isFromUniversalClipboard: isFromUniversalClipboard,
                sourceApp: sourceAppBundleID)
            // A read waiting for consent blocks its thread, so a second one would
            // only add another prompt. The source app is kept from this copy.
            if verdict == .ask, pendingRead != nil {
                queuedRead = request
                if consentWaitTask == nil { watchForConsentPrompt() }
                return
            }
            dropReads()
            let reader = self.reader
            let preferences = self.preferences
            let readID = UUID()
            lastContentReadAt = Date()
            watchForConsentPrompt()
            pendingReadID = readID
            pendingRead = Task { [weak self] in
                let payload = await Self.readDetached(reader, changeCount: change.count)
                let wasCancelled = Task.isCancelled
                self?.finishRead(
                    id: readID, request: request,
                    payload: wasCancelled
                        ? nil : payload.flatMap { Self.apply(preferences, to: $0) })
            }
        }

        private func finishRead(
            id: UUID, request: PendingReadRequest, payload: PasteboardCapture.Payload?
        ) {
            if let payload {
                onCapture?(
                    PasteboardCapture(
                        payload: payload,
                        sourceAppBundleID: request.sourceApp,
                        isFromUniversalClipboard: request.isFromUniversalClipboard,
                        change: request.change))
            }
            // A newer read owns the state below.
            guard pendingReadID == id else { return }
            pendingRead = nil
            pendingReadID = nil
            clearConsentWait()
            if let queued = queuedRead {
                queuedRead = nil
                scheduleRead(
                    change: queued.change,
                    isFromUniversalClipboard: queued.isFromUniversalClipboard,
                    sourceAppBundleID: queued.sourceApp)
            } else if payload == nil, pollTask != nil, accessPolicy.currentVerdict() == .denied {
                pauseForDenial()
            }
        }

        private func watchForConsentPrompt() {
            let threshold = consentWaitThreshold
            consentWaitTask = Task { [weak self] in
                try? await Task.sleep(for: threshold)
                // Read now: the first prompt ever is what turns the setting to Ask.
                guard !Task.isCancelled, let self, accessPolicy.currentVerdict() == .ask
                else { return }
                isWaitingForSystemConsent = true
                if status == .running { status = .waitingForSystemConsent }
            }
        }

        private func clearConsentWait() {
            consentWaitTask?.cancel()
            consentWaitTask = nil
            isWaitingForSystemConsent = false
            if status == .waitingForSystemConsent { status = .running }
        }

        /// Post-read safety net for mixed-representation items: drops or
        /// degrades payloads the preferences exclude (rich text falls back
        /// to its plain companion rather than disappearing).
        static func apply(
            _ preferences: CapturePreferences, to payload: PasteboardCapture.Payload
        ) -> PasteboardCapture.Payload? {
            switch payload {
            case .image where !preferences.captureImages:
                return nil
            case .fileReferences where !preferences.captureFileReferences:
                return nil
            case .richText(_, let plain) where !preferences.captureRichText:
                guard let plain, !plain.isEmpty else { return nil }
                return .text(plain)
            case .html(_, let plain) where !preferences.captureRichText:
                guard let plain, !plain.isEmpty else { return nil }
                return .text(plain)
            default:
                return payload
            }
        }

        /// A consent prompt can block a read for minutes, which Swift's shared
        /// thread pool cannot afford.
        nonisolated private static let readQueue = DispatchQueue(
            label: "com.johnny4young.gancho.pasteboard-read", qos: .userInitiated,
            attributes: .concurrent)

        /// The only content read, off the main actor (it may block under the
        /// "Ask" pasteboard permission). Cancellation is checked before the
        /// read starts; a read already in flight runs to completion but its
        /// result is dropped by the caller's cancellation guard.
        ///
        /// TOCTOU guard: `pollOnce` vetoed on the types observed at poll time,
        /// but this read returns whatever is on the pasteboard NOW. A fast
        /// A→B swap could slip vetoed content under the old change's clean
        /// types, so the CURRENT types are re-checked immediately before the
        /// payload read and a now-vetoed change is dropped silently — like a
        /// cancelled read; the next poll re-vetoes the new change anyway. The
        /// change count is compared before and after the read for the same
        /// reason: a newer copy must not be stored under this change's source.
        nonisolated private static func readDetached(
            _ reader: any PasteboardReading, changeCount: Int
        ) async -> PasteboardCapture.Payload? {
            let cancelled = CancellationFlag()
            if Task.isCancelled { cancelled.cancel() }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    readQueue.async {
                        guard !cancelled.isCancelled,
                            reader.currentChangeCount() == changeCount
                        else {
                            continuation.resume(returning: nil)
                            return
                        }
                        let typesNow = reader.currentTypes()
                        guard !typesNow.contains(Self.selfWriteMarker.rawValue),
                            SensitivePasteboardTypes.captureVeto.isDisjoint(with: typesNow)
                        else {
                            continuation.resume(returning: nil)
                            return
                        }
                        let payload = reader.readPayload()
                        continuation.resume(
                            returning: reader.currentChangeCount() == changeCount ? payload : nil)
                    }
                }
            } onCancel: {
                cancelled.cancel()
            }
        }
    }

    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false

        var isCancelled: Bool { lock.withLock { flag } }
        func cancel() { lock.withLock { flag = true } }
    }
#endif
