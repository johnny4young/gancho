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
        /// Like `copiedOnly`, but the content is a secret: it stays on this Mac,
        /// is cleared soon, and the user was already told so.
        case copiedSecret
        /// Nothing written or posted: the iPhone never receives a secret, so ⌘V
        /// in iPhone Mirroring would paste what the iPhone held before.
        case secretNotPasted
    }

    /// Seams injected for tests: writing the pasteboard, posting the key
    /// event, resolving the layout-aware keycode, and the permission check.
    public protocol PasteboardWriting: Sendable {
        /// Grows with every change to the pasteboard, whoever makes it.
        var changeCount: Int { get }
        /// Writes content with Gancho's self-write marker and the scope/markers
        /// described by `policy`.
        /// - Returns: the pasteboard change count this write made. It is not the
        ///   current one if another app copied before the write ended.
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
        /// - Returns: `true` if this call cleared the pasteboard.
        @discardableResult
        func clear(ifUnchangedSince changeCount: Int) -> Bool
    }

    extension PasteboardWriting {
        /// An explicit (Handoff-capable) non-concealed user copy.
        @discardableResult
        public func write(_ content: ClipContent, asPlainText: Bool) -> Int {
            write(content, asPlainText: asPlainText, policy: .explicitCopy())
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
    }

    public protocol KeyEventPosting: Sendable {
        /// Posts ⌘+keyCode down/up to the session event tap.
        func postCommandKey(keyCode: CGKeyCode)
        /// Posts keyCode down/up with no modifier.
        func postKey(keyCode: CGKeyCode)
    }

    /// Pastes a stored clip into the frontmost app: write to the pasteboard
    /// (marked as ours) and synthesize ⌘V. Requires Accessibility; degrades
    /// to copy-only when permission is missing.
    ///
    /// Synthetic ⌘V reads are governed by the target app's pasteboard
    /// permission, making the copy-only fallback a permanent safety net.
    @MainActor
    public final class PasteBackService {
        private let copier: SecretAwareCopier
        private let poster: any KeyEventPosting
        private let keyCodeForV: () -> CGKeyCode
        private let isAccessibilityTrusted: () -> Bool
        private let concealedLifetime: Duration
        private let sleep: @MainActor (Duration) async -> Void
        /// Ends once iPhone Mirroring had time to read the last paste into it.
        private var lastMirroringPasteRead: Task<Void, Never>?

        /// How long a concealed paste stays on the pasteboard before it is
        /// cleared — long enough to paste by hand after a copy-only outcome.
        nonisolated public static let defaultConcealedLifetime: Duration = .seconds(60)

        /// How long the target app gets to read a paste before the pasteboard
        /// changes again. 300 ms covers slow Electron apps comfortably.
        nonisolated static let readingTime: Duration = .milliseconds(300)

        /// - Parameter copier: makes the copy that replaces a paste when
        ///   Accessibility is missing. Pastes use its writer too.
        public init(
            copier: SecretAwareCopier,
            poster: any KeyEventPosting = SessionTapKeyEventPoster(),
            keyCodeForV: @escaping () -> CGKeyCode = {
                // Layout-aware: "V" is not at the QWERTY position on Dvorak;
                // Sauce resolves the CURRENT layout (Dvorak-QWERTY⌘ case).
                Sauce.shared.keyCode(for: .v)
            },
            isAccessibilityTrusted: @escaping () -> Bool = { AXIsProcessTrusted() },
            concealedLifetime: Duration = PasteBackService.defaultConcealedLifetime,
            sleep: @escaping @MainActor (Duration) async -> Void = {
                try? await Task.sleep(for: $0)
            }
        ) {
            self.copier = copier
            self.poster = poster
            self.keyCodeForV = keyCodeForV
            self.isAccessibilityTrusted = isAccessibilityTrusted
            self.concealedLifetime = concealedLifetime
            self.sleep = sleep
        }

        /// Whether a paste posts ⌘V, or degrades to copy-only.
        public var canPostPaste: Bool { isAccessibilityTrusted() }

        /// Pastes into the app in front, see `paste`. Only iPhone Mirroring waits
        /// for the check, since a secret is not pasted there. Its pastes go out
        /// in order, each one only if it is still in front.
        /// - Returns: nil when nothing was pasted because it no longer was.
        public func pasteIntoFrontApp(
            _ content: ClipContent, asPlainText: Bool, concealed: Bool?, parts: ClipParts?,
            currentTarget: @escaping @MainActor () -> String?
        ) async -> PasteBackOutcome? {
            let target = currentTarget()
            guard target == PasteboardWritePolicy.iPhoneMirroringBundleID, canPostPaste else {
                return paste(
                    content, asPlainText: asPlainText, concealed: concealed, parts: parts,
                    into: target)
            }
            let previous = lastMirroringPasteRead
            let task = Task { () -> PasteBackOutcome? in
                await previous?.value
                var isSecret = concealed
                if isSecret == nil {
                    isSecret = await copier.isSecret(content, parts: parts?.split(content) ?? [])
                }
                guard currentTarget() == target else { return nil }
                return paste(
                    content, asPlainText: asPlainText, concealed: isSecret, parts: parts,
                    into: target)
            }
            lastMirroringPasteRead = Task {
                if await task.value == .pasted { await sleep(Self.readingTime) }
            }
            return await task.value
        }

        /// Writes the clip and pastes it into the frontmost app.
        /// - Parameters:
        ///   - asPlainText: ⌥Enter path — strips rich representations.
        ///   - restorePrevious: restore what was on the pasteboard before,
        ///     after the target app had time to read (user-opt-in setting).
        ///   - concealed: whether the clip is a secret, nil when nobody checked:
        ///     then it is checked here, without delaying the paste. A secret is
        ///     written with the concealed/transient markers, kept to this Mac, and
        ///     cleared after ``defaultConcealedLifetime`` unless something else was
        ///     copied meanwhile (or the previous content is restored first). Into
        ///     iPhone Mirroring it is neither written nor pasted.
        ///   - parts: a merged clip's boundaries, so each part is checked too.
        ///   - target: bundle ID of the app that receives ⌘V, nil when unknown.
        @discardableResult
        func paste(
            _ content: ClipContent,
            asPlainText: Bool = false,
            restorePrevious: Bool = false,
            concealed: Bool? = nil,
            parts: ClipParts? = nil,
            into target: String? = nil
        ) -> PasteBackOutcome {
            // Without Accessibility the UI offers "Copy", so the write is one.
            guard isAccessibilityTrusted() else {
                let notice = copier.copy(
                    content, parts: parts?.split(content) ?? [], asPlainText: asPlainText,
                    concealed: concealed ?? false, insteadOfPaste: true)
                return notice == .secret ? .copiedSecret : .copiedOnly
            }
            // Checked before writing, so the user's clipboard stays as it was.
            if concealed == true, target == PasteboardWritePolicy.iPhoneMirroringBundleID {
                return .secretNotPasted
            }
            let writer = copier.writer
            let previous = restorePrevious ? writer.currentText() : nil
            let written: Int
            if let concealed {
                written = writer.write(
                    content, asPlainText: asPlainText,
                    policy: .paste(into: target, concealed: concealed))
                // A restore replaces the secret anyway; otherwise it must not
                // outlive its lifetime.
                if concealed, previous == nil {
                    copier.scheduleClear(ofSecretWrittenAt: written, after: concealedLifetime)
                }
            } else {
                written = copier.writeForPaste(
                    content, parts: parts?.split(content) ?? [], asPlainText: asPlainText,
                    into: target)
            }
            poster.postCommandKey(keyCode: keyCodeForV())

            if let previous {
                // Give the target app one beat to consume the paste.
                let sleep = self.sleep
                Task {
                    await sleep(Self.readingTime)
                    writer.writeIfUnchanged(
                        .text(previous), asPlainText: true, policy: .restore, since: written)
                }
            }
            return .pasted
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

    /// Real pasteboard writer. Every write carries the self-write marker so
    /// the capture monitor never re-captures Gancho's own paste-backs.
    public struct SystemPasteboardWriter: PasteboardWriting {
        typealias Prepare = @Sendable (NSPasteboard, NSPasteboard.ContentsOptions) -> Int

        private let pasteboardName: NSPasteboard.Name
        private let prepare: Prepare

        private var pasteboard: NSPasteboard { NSPasteboard(name: pasteboardName) }
        public var changeCount: Int { pasteboard.changeCount }

        public init() {
            self.init(pasteboardName: .general)
        }

        /// Tests write to a named pasteboard, and observe `prepare` because
        /// AppKit offers no way to read the host-only option back.
        init(
            pasteboardName: NSPasteboard.Name,
            prepare: @escaping Prepare = { $0.prepareForNewContents(with: $1) }
        ) {
            self.pasteboardName = pasteboardName
            self.prepare = prepare
        }

        @discardableResult
        public func write(
            _ content: ClipContent, asPlainText: Bool, policy: PasteboardWritePolicy
        ) -> Int {
            let pasteboard = self.pasteboard
            let written = prepare(pasteboard, policy.localOnly ? .currentHostOnly : [])
            // Markers go on before the content, so no reader — Gancho's own
            // monitor or another app's — ever sees the content without them.
            writeMarkers(for: policy, to: pasteboard)
            switch content {
            case .text(let text):
                pasteboard.setString(text, forType: .string)
            case .binary(let data, let typeIdentifier):
                // Rich → plain on request. Reading the RTF bytes as UTF-8 would
                // paste its markup; images have no plain form and paste as-is.
                if asPlainText, let string = content.plainText {
                    pasteboard.setString(string, forType: .string)
                } else {
                    pasteboard.setData(
                        data, forType: NSPasteboard.PasteboardType(typeIdentifier))
                }
            case .fileReferences(let paths):
                // writeObjects is what makes multi-file paste work in Finder.
                let urls = paths.map { URL(fileURLWithPath: $0) as NSURL }
                pasteboard.writeObjects(urls)
                // writeObjects adds new items; mark the result again.
                writeMarkers(for: policy, to: pasteboard)
            }
            return written
        }

        private func writeMarkers(for policy: PasteboardWritePolicy, to pasteboard: NSPasteboard) {
            for marker in policy.markerTypes {
                pasteboard.setString("1", forType: NSPasteboard.PasteboardType(marker))
            }
        }

        @discardableResult
        public func clear(ifUnchangedSince changeCount: Int) -> Bool {
            let pasteboard = self.pasteboard
            guard pasteboard.changeCount == changeCount else { return false }
            _ = prepare(pasteboard, .currentHostOnly)
            // The emptied board stays local-only and self-marked.
            pasteboard.setString("1", forType: MacPasteboardMonitor.selfWriteMarker)
            pasteboard.setString(
                "1", forType: NSPasteboard.PasteboardType(SensitivePasteboardTypes.transient))
            return true
        }

        @discardableResult
        public func writeIfUnchanged(
            _ content: ClipContent, asPlainText: Bool, policy: PasteboardWritePolicy,
            since changeCount: Int
        ) -> Int? {
            guard pasteboard.changeCount == changeCount else { return nil }
            return write(content, asPlainText: asPlainText, policy: policy)
        }

        public func currentText() -> String? {
            let pasteboard = self.pasteboard
            return Self.readRestorableText(
                changeCount: { pasteboard.changeCount },
                types: { NSPasteboardReader.allTypes(on: pasteboard) },
                readString: { pasteboard.string(forType: .string) })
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
