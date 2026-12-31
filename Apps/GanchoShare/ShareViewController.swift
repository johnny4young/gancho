import ClipboardCore
import GanchoAI
import GanchoKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Share-sheet entry point: extract text/URL/image attachments, then either
/// show what will be saved (title, boards, pin) or, with the instant switch
/// on, drop them in the App Group inbox at once.
///
/// Extensions live for seconds and avoid contending for SQLite during a share;
/// the sealed inbox hands captures off to the host app and other iOS surfaces
/// under a cross-process lock (see `SharedInbox`), and boards come from the
/// app's sealed snapshot.
final class ShareViewController: UIViewController {
    private var started = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        Task { await start() }
    }

    /// Fail closed: without the content key a deposit would leave plaintext
    /// clipboard content in the App Group container until the app's next
    /// launch. Losing one share is recoverable; leaking it is not.
    private func start() async {
        guard
            let key = try? StoreContentKey.load(
                keychainAccessGroup: KeychainPassphraseStore.iosSharedAccessGroup),
            let inbox = SharedInbox.inAppGroup(key: key)
        else { return finish(saved: false) }
        let extracted = await preparedCaptures()
        let captures = extracted.captures
        let leftOutForSize = extracted.leftOutForSize
        guard !captures.isEmpty || leftOutForSize else { return finish(saved: false) }
        if ShareSheetPreference.savesInstantly(), !leftOutForSize {
            let remaining = await Task.detached {
                captures.filter { (try? inbox.deposit($0)) == nil }
            }.value
            if remaining.isEmpty { return finish(saved: true) }
            // Surface undeposited items in the sheet so the user sees the failure
            // and can retry without duplicating items that already landed.
            let boards = SharedBoardSnapshot.inAppGroup(key: key)?.read() ?? []
            let model = ShareSheetModel(
                captures: remaining, suggestedTitle: suggestedTitle(for: remaining),
                boards: boards, leftOutForSize: false, inbox: inbox)
            model.saveFailed = true
            return present(model)
        }
        let boards = SharedBoardSnapshot.inAppGroup(key: key)?.read() ?? []
        present(
            ShareSheetModel(
                captures: captures, suggestedTitle: suggestedTitle(for: captures), boards: boards,
                leftOutForSize: leftOutForSize, inbox: inbox))
    }

    private func present(_ model: ShareSheetModel) {
        let sheet = UIHostingController(
            rootView: ShareSheetView(
                model: model,
                onSave: { [weak self] in
                    Task { if await model.save() { self?.finish(saved: true) } }
                },
                onCancel: { [weak self] in
                    self?.extensionContext?.cancelRequest(
                        withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
                },
                onNothingToSave: { [weak self] in self?.finish(saved: false) }))
        addChild(sheet)
        sheet.view.frame = view.bounds
        sheet.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(sheet.view)
        sheet.didMove(toParent: self)
    }

    /// A success tap confirms the capture landed; an error tap says it did
    /// not, rather than letting the sheet vanish as though it had.
    private func finish(saved: Bool) {
        UINotificationFeedbackGenerator().notificationOccurred(saved ? .success : .error)
        extensionContext?.completeRequest(returningItems: nil)
    }

    private func suggestedTitle(for captures: [SharedInbox.PreparedCapture]) -> String? {
        let item = extensionContext?.inputItems.compactMap { $0 as? NSExtensionItem }.first
        return ShareTitleSuggestion.title(
            attributedTitle: item?.attributedTitle?.string,
            contentText: item?.attributedContentText?.string,
            sharedTexts: captures.compactMap(\.capture.textRepresentation))
    }

    private struct PreparedBatch {
        let captures: [SharedInbox.PreparedCapture]
        let leftOutForSize: Bool
    }

    private enum ExtractedAttachment {
        case capture(PasteboardCapture)
        case skippedOversized
    }

    nonisolated private enum FileReadOutcome: Sendable {
        case data(Data)
        case oversized
        case unavailable
    }

    /// Tier-0 classification runs HERE: deterministic, <5ms, no model loads,
    /// inside the extension memory ceiling.
    private func preparedCaptures() async -> PreparedBatch {
        let providers = (extensionContext?.inputItems ?? [])
            .compactMap { $0 as? NSExtensionItem }
            .flatMap { $0.attachments ?? [] }
        let classifier = RuleClassifier()
        var accepted: [SharedInbox.PreparedCapture] = []
        var leftOutForSize = false
        for provider in providers {
            guard let extracted = await capture(from: provider) else { continue }
            switch extracted {
            case .skippedOversized:
                leftOutForSize = true
            case .capture(let capture):
                // An item over the capture cap would be dropped by the app; never queue it.
                // Measure only: converting a large TIFF here could exceed the extension's memory.
                guard
                    CaptureSizeLimits.default.evaluate(capture.payload, convertsTIFF: false)
                        .isAccepted
                else {
                    leftOutForSize = true
                    continue
                }
                let kind: ClipContentKind? =
                    switch capture.payload {
                    case .image: .image
                    default: capture.textRepresentation.map(classifier.classify)
                    }
                accepted.append(SharedInbox.PreparedCapture(capture: capture, kind: kind))
            }
        }
        return PreparedBatch(captures: accepted, leftOutForSize: leftOutForSize)
    }

    /// Richest-first extraction, mirroring the macOS reader's fidelity
    /// order: image > URL > plain text.
    private func capture(from provider: NSItemProvider) async -> ExtractedAttachment? {
        if let image = await imageCapture(from: provider) {
            return image
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
            let url = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier)
                as? URL
        {
            return .capture(PasteboardCapture(text: url.absoluteString))
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
            let item = try? await provider.loadItem(
                forTypeIdentifier: UTType.plainText.identifier)
        {
            if let text = item as? String, !text.isEmpty {
                return .capture(PasteboardCapture(text: text))
            }
            if let data = item as? Data, let text = String(data: data, encoding: .utf8),
                !text.isEmpty
            {
                return .capture(PasteboardCapture(text: text))
            }
        }
        return nil
    }

    /// The original image bytes under their own type (a JPEG stays a JPEG).
    /// Prefer file representation so oversized images fail closed on file size
    /// without loading full bytes into the 120 MB extension memory ceiling.
    private func imageCapture(from provider: NSItemProvider) async -> ExtractedAttachment? {
        guard
            let type = provider.registeredContentTypes.first(where: { $0.conforms(to: .image) })
        else { return nil }
        let maxBytes = CaptureSizeLimits.default.maxImageBytes
        switch await loadFile(type, from: provider, maxBytes: maxBytes) {
        case .data(let data):
            return .capture(
                PasteboardCapture(payload: .image(data: data, typeIdentifier: type.identifier)))
        case .oversized:
            return .skippedOversized
        case .unavailable:
            break
        }
        if let data = await loadData(type, from: provider) {
            guard data.count <= maxBytes else { return .skippedOversized }
            return .capture(
                PasteboardCapture(payload: .image(data: data, typeIdentifier: type.identifier)))
        }
        let item = try? await provider.loadItem(forTypeIdentifier: UTType.image.identifier)
        if let url = item as? URL {
            switch Self.readFileData(at: url, maxBytes: maxBytes) {
            case .data(let data):
                let fileType = UTType(filenameExtension: url.pathExtension) ?? type
                return .capture(
                    PasteboardCapture(
                        payload: .image(data: data, typeIdentifier: fileType.identifier)))
            case .oversized:
                return .skippedOversized
            case .unavailable:
                return nil
            }
        }
        if let png = (item as? UIImage)?.pngData() {
            guard png.count <= maxBytes else { return .skippedOversized }
            return .capture(
                PasteboardCapture(payload: .image(data: png, typeIdentifier: UTType.png.identifier))
            )
        }
        return nil
    }

    private func loadData(_ type: UTType, from provider: NSItemProvider) async -> Data? {
        await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(for: type) { data, _ in
                continuation.resume(returning: data)
            }
        }
    }

    /// The file only exists inside the completion handler, so check its size
    /// and read it there before returning.
    private func loadFile(
        _ type: UTType, from provider: NSItemProvider, maxBytes: Int
    ) async -> FileReadOutcome {
        await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(for: type, openInPlace: false) { url, _, _ in
                guard let url else {
                    continuation.resume(returning: .unavailable)
                    return
                }
                continuation.resume(returning: Self.readFileData(at: url, maxBytes: maxBytes))
            }
        }
    }

    /// Reject files above the image cap before loading their bytes into RAM.
    nonisolated private static func readFileData(at url: URL, maxBytes: Int) -> FileReadOutcome {
        if let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
            fileSize > maxBytes
        {
            return .oversized
        }
        guard let data = try? Data(contentsOf: url) else { return .unavailable }
        return data.count > maxBytes ? .oversized : .data(data)
    }
}
