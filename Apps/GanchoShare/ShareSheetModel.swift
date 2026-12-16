import ClipboardCore
import GanchoAI
import GanchoKit
import ImageIO
import Observation
import SwiftUI

/// What the share sheet will save and the choices made on it. The deposit is
/// the same sealed inbox file as an instant save, carrying the choices.
@MainActor @Observable final class ShareSheetModel {
    private(set) var captures: [SharedInbox.PreparedCapture]
    let boards: [Pinboard]
    var title: String
    var selectedBoardIDs: Set<UUID> = []
    var newBoardName: String?
    var isPinned = false
    var isSaving = false
    var saveFailed = false
    /// Some shared items were over the capture cap and won't be saved.
    var leftOutForSize: Bool
    /// A small decode of the first image, so the preview never holds the full
    /// bitmap inside the extension's memory ceiling.
    private(set) var thumbnail: Image?

    private let inbox: SharedInbox

    init(
        captures: [SharedInbox.PreparedCapture], suggestedTitle: String?, boards: [Pinboard],
        leftOutForSize: Bool = false, inbox: SharedInbox
    ) {
        self.captures = captures
        self.leftOutForSize = leftOutForSize
        self.boards = boards
        self.inbox = inbox
        title = suggestedTitle ?? ""
        thumbnail = captures.first.flatMap(Self.thumbnail(for:))
        isProtected = captures.first.map(Self.isProtected) ?? false
    }

    private static func isProtected(_ prepared: SharedInbox.PreparedCapture) -> Bool {
        let defaults = UserDefaults(suiteName: SharedInbox.appGroupID) ?? .standard
        let intelligence = IntelligencePreferences.load(from: defaults)
        let policy = intelligence.secretDetection
        let text = prepared.capture.textRepresentation.map { String($0.prefix(16_000)) }
        let kind = prepared.kind ?? .text
        if kind == .creditCard {
            let allowed =
                text.map {
                    policy.isAllowed(fullText: $0) || policy.isAllowed(fragment: $0)
                } ?? false
            if intelligence.detectSecrets, policy.isEnabled(.creditCards), !allowed {
                return true
            }
        } else if ClipSafePresentation.requiresMasking(kind: kind, isSensitive: false) {
            return true
        }
        guard intelligence.detectSecrets, let text else { return false }
        // The preview shows the start; the app checks the whole text on drain.
        return SensitiveDataDetector().detect(text, policy: policy) != nil
    }

    private static func thumbnail(for prepared: SharedInbox.PreparedCapture) -> Image? {
        guard case .image(let data, _) = prepared.capture.payload,
            let source = CGImageSourceCreateWithData(data as CFData, nil),
            let image = CGImageSourceCreateThumbnailAtIndex(
                source, 0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 108,
                    kCGImageSourceCreateThumbnailWithTransform: true
                ] as CFDictionary)
        else { return nil }
        return Image(decorative: image, scale: 3)
    }

    /// A secret the extension can see: masked kinds, and text the detector
    /// flags. It previews masked and takes no title.
    private(set) var isProtected: Bool

    /// The title applies to a single capture; several share one set of boards.
    var offersTitle: Bool { captures.count == 1 && !isProtected }

    var choices: SharedInbox.ShareChoices {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return SharedInbox.ShareChoices(
            title: offersTitle && !trimmed.isEmpty ? trimmed : nil,
            boardIDs: boards.map(\.id).filter(selectedBoardIDs.contains),
            newBoardName: newBoardName, isPinned: isPinned)
    }

    func toggle(_ board: Pinboard) {
        if selectedBoardIDs.remove(board.id) == nil { selectedBoardIDs.insert(board.id) }
    }

    /// True when every capture landed in the inbox. Sealing and writing run
    /// off the main thread, so a large image never freezes the sheet. Items that
    /// already landed are dropped so retrying never duplicates them.
    func save() async -> Bool {
        guard !isSaving, !captures.isEmpty else { return false }
        isSaving = true
        defer { isSaving = false }
        let inbox = inbox
        let currentChoices = choices
        let pending = captures
        let remaining = await Task.detached {
            pending.filter { capture in
                var prepared = capture
                prepared.choices = currentChoices
                return (try? inbox.deposit(prepared)) == nil
            }
        }.value
        captures = remaining
        thumbnail = remaining.first.flatMap(Self.thumbnail(for:))
        isProtected = remaining.first.map(Self.isProtected) ?? false
        saveFailed = !remaining.isEmpty
        return remaining.isEmpty
    }
}
