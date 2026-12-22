#if os(macOS)
    import AppKit
    import Foundation
    import GanchoKit
    import Sauce

    /// How a paste-back attempt ended — the UI picks the toast from this.
    public enum PasteBackOutcome: Sendable, Equatable {
        /// Content written AND the synthetic ⌘V was posted.
        case pasted
        /// Content written, but Accessibility permission is missing — the
        /// user pastes manually ("copied, paste with ⌘V").
        case copiedOnly
    }

    /// Seams injected for tests: writing the pasteboard, posting the key
    /// event, resolving the layout-aware keycode, and the permission check.
    public protocol PasteboardWriting: Sendable {
        /// Writes content with Gancho's self-write marker and the scope/markers
        /// described by `policy`.
        /// - Returns: the pasteboard change count right after the write.
        @discardableResult
        func write(_ content: ClipContent, asPlainText: Bool, policy: PasteboardWritePolicy) -> Int
        /// Writes content only while the pasteboard's change count is still
        /// `changeCount`: anything copied since then is left untouched.
        @discardableResult
        func writeIfUnchanged(
            _ content: ClipContent, asPlainText: Bool, policy: PasteboardWritePolicy,
            since changeCount: Int
        ) -> Int?
        /// Snapshot of the current general-pasteboard text for restoration.
        func currentText() -> String?
        /// Empties the pasteboard, but only while its change count is still
        /// `changeCount`: anything copied since then is left untouched.
        func clear(ifUnchangedSince changeCount: Int)
    }

    extension PasteboardWriting {
        /// An explicit (Handoff-capable) non-concealed user copy.
        @discardableResult
        public func write(_ content: ClipContent, asPlainText: Bool) -> Int {
            write(content, asPlainText: asPlainText, policy: .explicitCopy(concealed: false))
        }

        /// An explicit user copy that stays local and concealed/transient when
        /// `concealed` is true.
        @discardableResult
        public func write(_ content: ClipContent, asPlainText: Bool, concealed: Bool) -> Int {
            write(content, asPlainText: asPlainText, policy: .explicitCopy(concealed: concealed))
        }

        @discardableResult
        public func writeIfUnchanged(
            _ content: ClipContent, asPlainText: Bool, policy: PasteboardWritePolicy,
            since changeCount: Int
        ) -> Int? {
            write(content, asPlainText: asPlainText, policy: policy)
        }

        @discardableResult
        public func writeIfUnchanged(
            _ content: ClipContent, asPlainText: Bool, concealed: Bool, since changeCount: Int
        ) -> Int? {
            writeIfUnchanged(
                content, asPlainText: asPlainText, policy: .explicitCopy(concealed: concealed),
                since: changeCount)
        }
    }

    public protocol KeyEventPosting: Sendable {
        /// Posts ⌘+keyCode down/up to the session event tap.
        func postCommandKey(keyCode: CGKeyCode)
        /// Posts keyCode down/up with no modifier.
        func postKey(keyCode: CGKeyCode)
    }

    /// Pastes a stored clip into the frontmost app: write to the pasteboard
    /// (marked as ours) and synthesize ⌘V. Requires Accessibility; degrades
    /// to copy-only with a clear outcome when the permission is missing.
    ///
    /// Privacy-spike note: the synthetic ⌘V makes the TARGET app read the
    /// pasteboard; under future OS enforcement that read is governed by the
    /// target's own permission. The copy-only fallback is therefore also the
    /// long-term safety net, not just the no-permission path.
    @MainActor
    public final class PasteBackService {
        private let writer: any PasteboardWriting
        private let poster: any KeyEventPosting
        private let keyCodeForV: () -> CGKeyCode
        private let isAccessibilityTrusted: () -> Bool
        private let concealedLifetime: Duration

        /// How long a concealed paste stays on the pasteboard before it is
        /// cleared — long enough to paste by hand after a copy-only outcome.
        nonisolated public static let defaultConcealedLifetime: Duration = .seconds(60)

        public init(
            writer: any PasteboardWriting = SystemPasteboardWriter(),
            poster: any KeyEventPosting = SessionTapKeyEventPoster(),
            keyCodeForV: @escaping () -> CGKeyCode = {
                // Layout-aware: "V" is not at the QWERTY position on Dvorak;
                // Sauce resolves the CURRENT layout (Dvorak-QWERTY⌘ case).
                Sauce.shared.keyCode(for: .v)
            },
            isAccessibilityTrusted: @escaping () -> Bool = { AXIsProcessTrusted() },
            concealedLifetime: Duration = PasteBackService.defaultConcealedLifetime
        ) {
            self.writer = writer
            self.poster = poster
            self.keyCodeForV = keyCodeForV
            self.isAccessibilityTrusted = isAccessibilityTrusted
            self.concealedLifetime = concealedLifetime
        }

        /// Whether a paste posts ⌘V, or degrades to copy-only.
        public var canPostPaste: Bool { isAccessibilityTrusted() }

        /// Writes the clip and pastes it into the frontmost app.
        /// - Parameters:
        ///   - asPlainText: ⌥Enter path — strips rich representations.
        ///   - restorePrevious: restore what was on the pasteboard before,
        ///     after the target app had time to read (user-opt-in setting).
        ///   - concealed: the clip is a secret. It is written with the
        ///     concealed/transient markers, kept to this Mac, and cleared after
        ///     ``defaultConcealedLifetime`` unless something else was copied
        ///     meanwhile (or the previous content is restored first).
        @discardableResult
        public func paste(
            _ content: ClipContent,
            asPlainText: Bool = false,
            restorePrevious: Bool = false,
            concealed: Bool = false
        ) -> PasteBackOutcome {
            let previous = restorePrevious ? writer.currentText() : nil
            let written = writer.write(
                content, asPlainText: asPlainText, policy: .pasteBack(concealed: concealed))
            let trusted = isAccessibilityTrusted()
            // A restore (which only follows a posted ⌘V) replaces the secret
            // anyway; otherwise it must not outlive its lifetime.
            if concealed, previous == nil || !trusted {
                scheduleClear(ifUnchangedSince: written)
            }

            guard trusted else {
                return .copiedOnly
            }
            poster.postCommandKey(keyCode: keyCodeForV())

            if let previous {
                // Give the target app one beat to consume the paste before
                // restoring (300ms covers slow electron apps comfortably).
                let writer = self.writer
                Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    writer.writeIfUnchanged(
                        .text(previous), asPlainText: true, policy: .restore, since: written)
                }
            }
            return .pasted
        }

        private func scheduleClear(ifUnchangedSince changeCount: Int) {
            let writer = self.writer
            let lifetime = concealedLifetime
            Task {
                try? await Task.sleep(for: lifetime)
                writer.clear(ifUnchangedSince: changeCount)
            }
        }

        /// Longer than this, the caret stays at the end: a burst of synthetic
        /// keys would lag visibly in the target app.
        public static let maximumCaretMove = 2_000
        private static let leftArrowKeyCode: CGKeyCode = 123

        /// Moves the caret back through just-pasted text, for a snippet's {cursor}.
        public func moveCaretBack(by characters: Int) {
            guard characters > 0, characters <= Self.maximumCaretMove, isAccessibilityTrusted()
            else { return }
            for _ in 0..<characters { poster.postKey(keyCode: Self.leftArrowKeyCode) }
        }
    }

    /// Internal seam over `NSPasteboard.general` so unit tests can assert
    /// `.currentHostOnly` vs `clearContents()` and marker ordering without
    /// mutating the user's live clipboard.
    protocol PasteboardBacking: Sendable {
        var changeCount: Int { get }
        func prepareForNewContents(localOnly: Bool)
        func setString(_ string: String, forType type: NSPasteboard.PasteboardType)
        func setData(_ data: Data, forType type: NSPasteboard.PasteboardType)
        func writeFileURLs(_ urls: [URL])
        func stringForStringType() -> String?
        func allTypes() -> Set<String>
    }

    private struct GeneralPasteboardBacking: PasteboardBacking {
        var changeCount: Int { NSPasteboard.general.changeCount }

        func prepareForNewContents(localOnly: Bool) {
            let pasteboard = NSPasteboard.general
            if localOnly {
                _ = pasteboard.prepareForNewContents(with: .currentHostOnly)
            } else {
                pasteboard.clearContents()
            }
        }

        func setString(_ string: String, forType type: NSPasteboard.PasteboardType) {
            NSPasteboard.general.setString(string, forType: type)
        }

        func setData(_ data: Data, forType type: NSPasteboard.PasteboardType) {
            NSPasteboard.general.setData(data, forType: type)
        }

        func writeFileURLs(_ urls: [URL]) {
            NSPasteboard.general.writeObjects(urls.map { $0 as NSURL })
        }

        func stringForStringType() -> String? {
            NSPasteboard.general.string(forType: .string)
        }

        func allTypes() -> Set<String> {
            NSPasteboardReader.allTypes(on: NSPasteboard.general)
        }
    }

    /// Real pasteboard writer. Every write carries the self-write marker so
    /// the capture monitor never re-captures Gancho's own paste-backs.
    public struct SystemPasteboardWriter: PasteboardWriting {
        private let backing: any PasteboardBacking

        public init() {
            self.backing = GeneralPasteboardBacking()
        }

        init(backing: any PasteboardBacking) {
            self.backing = backing
        }

        @discardableResult
        public func write(
            _ content: ClipContent, asPlainText: Bool, policy: PasteboardWritePolicy
        ) -> Int {
            backing.prepareForNewContents(localOnly: policy.localOnly)
            // Markers go on before the content, so no reader — Gancho's own
            // monitor or another app's — ever sees the content without them.
            writeMarkers(for: policy)
            switch content {
            case .text(let text):
                backing.setString(text, forType: .string)
            case .binary(let data, let typeIdentifier):
                // Rich → plain on request. Reading the RTF bytes as UTF-8 would
                // paste its markup; images have no plain form and paste as-is.
                if asPlainText, let string = content.plainText {
                    backing.setString(string, forType: .string)
                } else {
                    backing.setData(data, forType: NSPasteboard.PasteboardType(typeIdentifier))
                }
            case .fileReferences(let paths):
                // writeObjects is what makes multi-file paste work in Finder.
                let urls = paths.map { URL(fileURLWithPath: $0) }
                backing.writeFileURLs(urls)
                // writeObjects replaces item metadata; re-stamp markers after it.
                writeMarkers(for: policy)
            }
            return backing.changeCount
        }

        private func writeMarkers(for policy: PasteboardWritePolicy) {
            for marker in policy.markerTypes {
                backing.setString("1", forType: NSPasteboard.PasteboardType(marker))
            }
        }

        /// The nspasteboard.org markers that ask other clipboard managers not to
        /// show or record a concealed write — the same ones Gancho honours on capture.
        public static let concealedMarkers: [NSPasteboard.PasteboardType] = [
            NSPasteboard.PasteboardType(SensitivePasteboardTypes.concealed),
            NSPasteboard.PasteboardType(SensitivePasteboardTypes.transient)
        ]

        public func clear(ifUnchangedSince changeCount: Int) {
            guard backing.changeCount == changeCount else { return }
            backing.prepareForNewContents(localOnly: true)
            // The emptied board stays local-only and self-marked.
            backing.setString("1", forType: MacPasteboardMonitor.selfWriteMarker)
            backing.setString(
                "1", forType: NSPasteboard.PasteboardType(SensitivePasteboardTypes.transient))
        }

        @discardableResult
        public func writeIfUnchanged(
            _ content: ClipContent, asPlainText: Bool, policy: PasteboardWritePolicy,
            since changeCount: Int
        ) -> Int? {
            guard backing.changeCount == changeCount else { return nil }
            return write(content, asPlainText: asPlainText, policy: policy)
        }

        public func currentText() -> String? {
            Self.readRestorableText(
                changeCount: { backing.changeCount },
                types: { backing.allTypes() },
                readString: { backing.stringForStringType() })
        }

        /// Checks capture-veto markers before reading text, then re-checks
        /// `changeCount` and `types` after reading so a concurrent swap cannot
        /// leak a secret into `restorePrevious`.
        public static func readRestorableText(
            changeCount: () -> Int,
            types: () -> Set<String>,
            readString: () -> String?
        ) -> String? {
            let beforeCount = changeCount()
            let beforeTypes = types()
            guard SensitivePasteboardTypes.allowsInternalRead(types: beforeTypes) else {
                return nil
            }
            let text = readString()
            guard changeCount() == beforeCount else { return nil }
            let afterTypes = types()
            return restorableText(text, types: beforeTypes.union(afterTypes))
        }

        /// Drops prior pasteboard text carrying capture-veto markers so
        /// `restorePrevious` never re-writes another app's secret unconcealed.
        public static func restorableText(_ text: String?, types: Set<String>) -> String? {
            guard SensitivePasteboardTypes.allowsInternalRead(types: types) else { return nil }
            return text
        }
    }

    /// Posts to `.cgSessionEventTap` — the level that reaches sandboxed and
    /// secure-input-aware targets (Mac App Store compatible; prior art:
    /// Paste, PastePal).
    public struct SessionTapKeyEventPoster: KeyEventPosting {
        public init() {}

        public func postCommandKey(keyCode: CGKeyCode) {
            let source = CGEventSource(stateID: .combinedSessionState)
            let down = CGEvent(
                keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
            let up = CGEvent(
                keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
            down?.flags = .maskCommand
            up?.flags = .maskCommand
            down?.post(tap: .cgSessionEventTap)
            up?.post(tap: .cgSessionEventTap)
        }

        public func postKey(keyCode: CGKeyCode) {
            let source = CGEventSource(stateID: .combinedSessionState)
            let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
            let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
            // A Shift still held would otherwise select what was just pasted.
            down?.flags = []
            up?.flags = []
            down?.post(tap: .cgSessionEventTap)
            up?.post(tap: .cgSessionEventTap)
        }
    }
#endif
