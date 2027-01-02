import AppIntents
import ClipboardCore
import GanchoAI
import GanchoKit
import UIKit
import WidgetKit

/// The intents ARE the public API: they open the same App Group store and
/// run the same classification pipeline the UI uses — no logic forks.
/// Reachable from Shortcuts, the Action Button, Back Tap, and Spotlight.
/// `IntentStore` + `SaveClipboardIntent` live in `Apps/GanchoShared` so the
/// widget extension can reuse them (App Intents in a widget need target
/// membership in both the app and the extension).

/// Clip-type filter for Shortcuts — mirrors the app's type rail so a shortcut
/// can scope a search ("the last *link* about…").
enum ClipKindFilterAppEnum: String, AppEnum {
    case any, text, link, code, color, image, secret

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Clip type"
    static let caseDisplayRepresentations: [ClipKindFilterAppEnum: DisplayRepresentation] = [
        .any: "Any", .text: "Text", .link: "Link", .code: "Code",
        .color: "Color", .image: "Image", .secret: "Secret"
    ]

    /// The concrete kinds this filter matches (nil = no restriction).
    var clipKinds: Set<ClipContentKind>? {
        switch self {
        case .any: nil
        case .text: [.text]
        case .link: [.url]
        case .code: [.code, .json, .uuid]
        case .color: [.color]
        case .image: [.image]
        case .secret: [.secret, .jwt, .creditCard]
        }
    }
}

/// Full-text search over history, returning entities Shortcuts can chain.
struct SearchClipIntent: AppIntent {
    static let title: LocalizedStringResource = "Search Clips"
    static let description = IntentDescription("Finds clips in your Gancho history.")
    /// No clip preview is shown from a locked iPhone.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @Parameter(title: "Search for")
    var query: String

    @Parameter(title: "Type", default: .any)
    var kind: ClipKindFilterAppEnum

    @Parameter(title: "Maximum results", default: 10)
    var maxResults: Int

    func perform() async throws -> some IntentResult & ReturnsValue<[ClipEntity]> {
        let store = try await IntentStore.openWithSharedItems()
        // Clamp so a shortcut can't ask for a runaway or empty result set.
        let limit = min(max(maxResults, 1), 100)
        let hits = try await store.search(
            ClipSearchQuery(text: query, kinds: kind.clipKinds), limit: limit)
        return .result(value: hits.map(ClipEntity.init))
    }
}

/// "Copy the last URL I copied" — the canonical chained-shortcut use case.
struct CopyLastURLIntent: AppIntent {
    static let title: LocalizedStringResource = "Copy Last URL"
    static let description = IntentDescription(
        "Puts the most recent URL from your history back on the clipboard.")
    /// Nothing reaches the pasteboard from a locked iPhone.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let store = try await IntentStore.openWithSharedItems()
        // A filter-only search reaches every non-sensitive URL, not just a recent window.
        let item = try await store.search(
            ClipSearchQuery(text: "", kinds: [.url], excludesSensitive: true), limit: 1
        ).first
        guard let item,
            let payload = await ClipSafeDelivery.load(
                id: item.id,
                metadata: { try await store.item(id: $0) },
                content: { try await store.content(for: $0) }),
            case .text(let url) = payload.content
        else {
            return .result(dialog: "No URLs in your history yet.")
        }
        UIPasteboard.general.string = url
        return .result(dialog: "Copied.")
    }
}

/// Panic button: wipe everything sensitive, now.
/// Runs while the device is locked, since it deletes and shows no clip.
struct ClearSensitiveIntent: AppIntent {
    static let title: LocalizedStringResource = "Clear Sensitive Clips"
    static let description = IntentDescription(
        "Deletes every clip Gancho marked as sensitive (keys, cards, passwords).")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let store = try IntentStore.open()
        // Before the inbox, so a failure there never holds back the stored ones, and
        // after it, for one the app stored meanwhile.
        var removed = try await store.deleteAllSensitive()
        let shared = try? await IntentStore.discardSensitiveSharedItems(in: store)
        removed += try await store.deleteAllSensitive() + (shared?.removed ?? 0)
        if removed > 0 { WidgetCenter.shared.reloadAllTimelines() }
        guard shared?.unchecked == 0 else {
            return .result(
                dialog:
                    "Removed \(removed) sensitive clips. Some shared items couldn’t be checked. Open Gancho to review them."
            )
        }
        return .result(dialog: "Removed \(removed) sensitive clips.")
    }
}

/// "Ask your clipboard" from Shortcuts: a grounded, on-device answer over your
/// history. Uses the same `ClipboardQA` coordinator as the app — retrieval and
/// the sensitive-clip filtering are shared, not forked.
struct AskClipboardIntent: AppIntent {
    static let title: LocalizedStringResource = "Ask Your Clipboard"
    static let description = IntentDescription(
        "Answers a question grounded only in your clip history, on-device.")
    /// The answer quotes the history, so a locked iPhone never gives one.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @Parameter(title: "Question")
    var question: String

    func perform() async throws -> some IntentResult & ProvidesDialog {
        // Disambiguate the two reasons answer() returns .unavailable: a blank
        // question is the user's mistake, not a missing model.
        guard !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .result(dialog: "Ask a question about your clips first.")
        }
        guard ClipboardQA.isAvailable else {
            return .result(dialog: "Ask needs Apple Intelligence on this device.")
        }
        let store = try await IntentStore.openWithSharedItems()
        // The same device-local toggle the app's Ask uses.
        let useSemantic = await MainActor.run {
            IntelligencePreferences.load(from: SharedCapture.preferences).semanticSearch
        }
        switch await ClipboardQA().answer(
            question: question, store: store, useSemantic: useSemantic)
        {
        case .unavailable:
            return .result(dialog: "Ask needs Apple Intelligence on this device.")
        case .noMatch:
            return .result(dialog: "Nothing in your clipboard matches that.")
        case .failed:
            return .result(dialog: "Couldn’t answer that — try again.")
        case .answered(let text, _):
            return .result(dialog: "\(text)")
        }
    }
}

/// Clips as entities so Shortcuts can pass user-selected references between
/// actions. This is deliberately not an `IndexedEntity`: Gancho does not donate
/// raw clipboard history to Spotlight.
struct ClipEntity: AppEntity, Identifiable {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Clip"
    /// Siri and Shortcuts can list clips before an intent runs. iOS reads this from 27.3 on.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    static let defaultQuery = ClipEntityQuery()

    let id: UUID
    let preview: String
    let kind: String

    init(item: ClipItem) {
        id = item.id
        preview = ClipSafePresentation.displayText(for: item)
        kind = item.kind.rawValue
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(preview)",
            subtitle: LocalizedStringResource(String.LocalizationValue(kind)))
    }
}

struct ClipEntityQuery: EntityQuery {
    func entities(for identifiers: [UUID]) async throws -> [ClipEntity] {
        let store = try IntentStore.open()
        return try await store.items(ids: identifiers).map(ClipEntity.init)
    }

    func suggestedEntities() async throws -> [ClipEntity] {
        let store = try await IntentStore.openWithSharedItems()
        return try await store.items(offset: 0, limit: 10).map(ClipEntity.init)
    }
}

/// Spotlight/Siri surfacing with zero setup.
struct GanchoShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SaveClipboardIntent(),
            phrases: [
                "Save my clipboard in \(.applicationName)",
                "Capture clipboard with \(.applicationName)"
            ],
            shortTitle: "Save Clipboard",
            systemImageName: "square.and.arrow.down")
        AppShortcut(
            intent: ClearSensitiveIntent(),
            phrases: ["Clear sensitive clips in \(.applicationName)"],
            shortTitle: "Clear Sensitive",
            systemImageName: "trash.slash")
        AppShortcut(
            intent: CopyLastURLIntent(),
            phrases: ["Copy my last URL from \(.applicationName)"],
            shortTitle: "Copy Last URL",
            systemImageName: "link")
        AppShortcut(
            intent: SearchClipIntent(),
            phrases: ["Search clips in \(.applicationName)"],
            shortTitle: "Search Clips",
            systemImageName: "magnifyingglass")
        AppShortcut(
            intent: PinClipIntent(),
            phrases: ["Pin a clip in \(.applicationName)"],
            shortTitle: "Pin Clip",
            systemImageName: "pin")
        AppShortcut(
            intent: AskClipboardIntent(),
            phrases: [
                "Ask \(.applicationName) about my clipboard",
                "Ask my clipboard in \(.applicationName)"
            ],
            shortTitle: "Ask Clipboard",
            systemImageName: "sparkles")
    }
}
