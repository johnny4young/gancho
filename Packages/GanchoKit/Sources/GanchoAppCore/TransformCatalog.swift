import Foundation
import GanchoAI
import GanchoKit

/// One deterministic step of the peek's Transform pipeline: a text transform
/// or one of the kind's developer actions. Pure, offline, no model.
public enum TransformStep: Hashable, Sendable {
    case text(PasteTransform)
    case dev(DevActions.ActionID)

    /// English title; the UI localizes it through the String Catalog.
    public var title: String {
        switch self {
        case .text(let transform): transform.title
        case .dev(let id): DevActions.action(id).title
        }
    }

    public var id: String {
        switch self {
        case .text(let transform): "text-\(transform.rawValue)"
        case .dev(let id): "dev-\(id.rawValue)"
        }
    }

    /// The recipe step that runs this transform.
    public var recipeActionID: String {
        switch self {
        case .text(let transform): "transform.\(transform.rawValue)"
        case .dev(let id): TextActionCatalog.devPrefix + id.rawValue
        }
    }

    public init?(recipeActionID: String) {
        if recipeActionID.hasPrefix("transform."),
            let transform = PasteTransform(rawValue: String(recipeActionID.dropFirst(10)))
        {
            self = .text(transform)
        } else if recipeActionID.hasPrefix(TextActionCatalog.devPrefix),
            let id = DevActions.ActionID(
                rawValue: String(recipeActionID.dropFirst(TextActionCatalog.devPrefix.count)))
        {
            self = .dev(id)
        } else {
            return nil
        }
    }

    public func apply(to text: String) throws -> String {
        switch self {
        case .text(let transform): transform.apply(to: text)
        case .dev(let id): try DevActions.run(id, on: text)
        }
    }
}

/// The steps a pipeline runs in order. Capped like a text recipe.
public struct TransformPipeline: Equatable, Sendable {
    public static let maximumSteps = 8

    public private(set) var steps: [TransformStep] = []

    public init(steps: [TransformStep] = []) {
        self.steps = Array(steps.prefix(Self.maximumSteps))
    }

    public var isEmpty: Bool { steps.isEmpty }
    public var isFull: Bool { steps.count >= Self.maximumSteps }

    public mutating func append(_ step: TransformStep) {
        guard !isFull else { return }
        steps.append(step)
    }

    public mutating func remove(at index: Int) {
        guard steps.indices.contains(index) else { return }
        steps.remove(at: index)
    }

    /// Moves one step to a new position (an index into the list after removal).
    public mutating func move(from source: Int, to destination: Int) {
        guard steps.indices.contains(source), source != destination else { return }
        let step = steps.remove(at: source)
        steps.insert(step, at: min(max(destination, 0), steps.count))
    }

    /// The steps as a deterministic text recipe, ready to save.
    public func recipe(named name: String) -> TextRecipe {
        TextRecipe(name: name, steps: steps.map { TextActionStep(actionID: $0.recipeActionID) })
    }

    public enum Outcome: Equatable, Sendable {
        case text(String)
        /// The step at this index can't transform what reached it.
        case failed(stepIndex: Int)
    }

    /// How far the steps got: the last valid output ahead of the first failing step.
    public struct Evaluation: Equatable, Sendable {
        public let lastValidOutput: String
        public let failedStepIndex: Int?
    }

    public func evaluate(on text: String) -> Evaluation {
        guard !steps.isEmpty else {
            return Evaluation(lastValidOutput: text, failedStepIndex: nil)
        }
        let maxBytes = TextRecipeExecutor.maximumUTF8Bytes
        guard text.utf8.count <= maxBytes else {
            return Evaluation(lastValidOutput: text, failedStepIndex: 0)
        }
        var current = text
        for (index, step) in steps.enumerated() {
            guard let next = try? step.apply(to: current), next.utf8.count <= maxBytes else {
                return Evaluation(lastValidOutput: current, failedStepIndex: index)
            }
            current = next
        }
        return Evaluation(lastValidOutput: current, failedStepIndex: nil)
    }

    public func run(on text: String) -> Outcome {
        let evaluation = evaluate(on: text)
        if let failed = evaluation.failedStepIndex { return .failed(stepIndex: failed) }
        return .text(evaluation.lastValidOutput)
    }

    /// Adds `step` where it can run: in place of the first failing step, else at
    /// the end. Returns false when a full chain has no failing step to replace.
    @discardableResult
    public mutating func chain(_ step: TransformStep, on source: String) -> Bool {
        if let failed = evaluate(on: source).failedStepIndex {
            steps[failed] = step
            return true
        }
        guard !isFull else { return false }
        steps.append(step)
        return true
    }
}

/// One evaluation of a pipeline over its source, and the kind its output suggests.
public struct TransformChain: Equatable, Sendable {
    public let pipeline: TransformPipeline
    public let evaluation: TransformPipeline.Evaluation
    public let outputKind: ClipContentKind

    public init(pipeline: TransformPipeline, source: String, sourceKind: ClipContentKind) {
        self.pipeline = pipeline
        evaluation = pipeline.evaluate(on: source)
        outputKind =
            pipeline.isEmpty
            ? sourceKind
            : TransformCatalog.inferredKind(
                for: evaluation.lastValidOutput, fallbackKind: sourceKind)
    }

    /// The text that pastes: nil while empty or while a step fails.
    public var result: String? {
        pipeline.isEmpty || evaluation.failedStepIndex != nil ? nil : evaluation.lastValidOutput
    }

    /// Whether `TransformPipeline.chain` would take another step.
    public var acceptsStep: Bool { evaluation.failedStepIndex != nil || !pipeline.isFull }
}

/// Keeps the last chain so repeated reads in one render run the pipeline once.
public final class TransformChainMemo {
    private var key: (pipeline: TransformPipeline, source: String, kind: ClipContentKind)?
    private var cached: TransformChain?

    public init() {}

    public func chain(
        _ pipeline: TransformPipeline, source: String, sourceKind: ClipContentKind
    ) -> TransformChain {
        if let key, let cached, key.pipeline == pipeline, key.kind == sourceKind,
            key.source == source
        {
            return cached
        }
        let chain = TransformChain(pipeline: pipeline, source: source, sourceKind: sourceKind)
        key = (pipeline, source, sourceKind)
        cached = chain
        return chain
    }
}

/// A verb of the clip itself: what the dock's buttons and their keys run.
public enum ClipVerb: String, CaseIterable, Hashable, Sendable {
    case paste
    case pastePlain = "paste-plain"
    case copy
    case convert, stack, pin, board, context
    case imageText = "image-copy-text"
    case openURL = "open-url"
    case revealInFinder = "reveal-in-finder"
    case markdownLink = "markdown-link"
    case popOut = "pop-out"
    case shortcuts
    case delete

    /// The dock action this verb runs; nil for the verbs only the panel lists.
    public var dockID: String? {
        switch self {
        case .openURL, .revealInFinder, .markdownLink, .popOut, .shortcuts, .delete: nil
        case .imageText: rawValue
        default: "preview-\(rawValue)"
        }
    }
}

/// The single action list: what each row of the ⌘K panel does.
public enum TransformRow: Hashable, Sendable, Identifiable {
    /// Runs a verb of the clip, as its dock button does.
    case verb(ClipVerb)
    /// Opens the text recipes.
    case recipes
    /// Opens the pipeline with this step and its before / after.
    case step(TransformStep)
    /// An on-device rewrite into the result box.
    case smartPaste(SmartPasteAction)
    /// A translation into an installed language, by code.
    case translate(String)
    /// Opens the field to describe a change in words.
    case describeChange
    /// Runs a change request the user saved.
    case savedPrompt(String)

    public var id: String {
        switch self {
        case .verb(let verb): "verb-\(verb.rawValue)"
        case .recipes: "recipes"
        case .step(let step): step.id
        case .smartPaste(let action): "smart-\(action.rawValue)"
        case .translate(let code): "translate-\(code)"
        case .describeChange: "describe-change"
        case .savedPrompt(let prompt): "prompt-\(prompt)"
        }
    }

    /// The row's accessibility identifier in the panel.
    public var panelIdentifier: String {
        if case .verb(let verb) = self { return "action-row-\(verb.rawValue)" }
        return "transform-row-\(id)"
    }

    /// Words a filter matches beside the title, in every language.
    var aliases: String {
        switch self {
        case .verb(.openURL): "browser web safari chrome link url abrir navegador"
        case .verb(.revealInFinder):
            "finder file folder path show revelar mostrar archivo carpeta ruta"
        case .verb(.markdownLink): "md"
        case .verb(.popOut): "detach float window separar desacoplar flotar flotante ventana"
        default: ""
        }
    }
}

public struct TransformGroup: Equatable, Sendable, Identifiable {
    public enum Kind: Hashable, Sendable {
        /// The clip's verbs, first in the panel.
        case clip
        /// The clip's own developer actions, titled by its kind.
        case clipKind(ClipContentKind)
        case text, moreDevActions, recipes, smartPaste
    }

    public let kind: Kind
    public let rows: [TransformRow]
    public var id: Kind { kind }
}

public enum TransformCatalog {
    /// The clip's verbs in panel order: the dock's actions on offer, Open in browser
    /// and Reveal in Finder when the clip resolves to one, a link's Markdown copy,
    /// Pop out when detachable, the shortcuts card when the panel hosts the peek,
    /// then Delete unless an inline edit is open.
    public static func clipGroup(
        dockIDs: [String], markdownLink: Bool,
        openURL: Bool = false, revealInFinder: Bool = false,
        popOut: Bool = false, shortcuts: Bool = false,
        deletes: Bool = true
    ) -> TransformGroup {
        let verbs = ClipVerb.allCases.filter { verb in
            switch verb {
            case .openURL: openURL
            case .revealInFinder: revealInFinder
            case .markdownLink: markdownLink
            case .popOut: popOut
            case .shortcuts: shortcuts
            case .delete: deletes
            default: verb.dockID.map(dockIDs.contains) ?? false
            }
        }
        return TransformGroup(kind: .clip, rows: verbs.map(TransformRow.verb))
    }

    /// The highlighted row after ↑ or ↓: it stops at either end, so ↑ from the
    /// first row never lands on the last one.
    public static func movedHighlight(_ index: Int, by delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(index + delta, 0), count - 1)
    }

    /// The same move, stepping over rows that can't run; with none ahead it stays put.
    public static func movedHighlight(
        _ index: Int, by delta: Int, count: Int, isEnabled: (Int) -> Bool
    ) -> Int {
        var next = index
        while true {
            let step = movedHighlight(next, by: delta, count: count)
            guard step != next else { return index }
            next = step
            if isEnabled(next) { return next }
        }
    }

    /// What the popover offers for a clip, in order: the kind's own actions
    /// first, then text transforms, recipes and on-device Smart paste.
    /// `plainText` stays out: Paste plain already covers it.
    public static func groups(
        kind: ClipContentKind, includesRecipes: Bool, smartPaste: Bool, modelAvailable: Bool,
        translationCodes: [String], describeChange: Bool = false, savedPrompts: [String] = []
    ) -> [TransformGroup] {
        var groups: [TransformGroup] = []
        let dev = DevActions.actions(for: kind).map { TransformRow.step(.dev($0.id)) }
        if !dev.isEmpty { groups.append(TransformGroup(kind: .clipKind(kind), rows: dev)) }
        groups.append(
            TransformGroup(
                kind: .text,
                rows: PasteTransform.allCases.filter { $0 != .plainText }.map { .step(.text($0)) }))
        if includesRecipes { groups.append(TransformGroup(kind: .recipes, rows: [.recipes])) }
        if smartPaste {
            // Redact PII is deterministic, so it stays without the model.
            let actions = SmartPasteAction.allCases.filter { $0 == .redactPII || modelAvailable }
            // The caller decides availability: the model, and a text that fits.
            let described: [TransformRow] =
                describeChange ? [.describeChange] + savedPrompts.map(TransformRow.savedPrompt) : []
            let rows =
                described + actions.map(TransformRow.smartPaste)
                + translationCodes.map(TransformRow.translate)
            if !rows.isEmpty { groups.append(TransformGroup(kind: .smartPaste, rows: rows)) }
        }
        return groups
    }

    /// Keeps the rows whose title or alias contains every word of the query,
    /// ignoring case and diacritics; empty groups drop out.
    public static func matching(
        _ groups: [TransformGroup], query: String, title: (TransformRow) -> String
    ) -> [TransformGroup] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return groups }
        return groups.compactMap { group in
            let rows = group.rows.filter { row in
                let haystack = "\(title(row)) \(row.aliases)"
                return words.allSatisfy {
                    haystack.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive])
                        != nil
                }
            }
            return rows.isEmpty ? nil : TransformGroup(kind: group.kind, rows: rows)
        }
    }

    public enum StepSectionKind: Hashable, Sendable {
        case suggested(ClipContentKind)
        case text
        case moreDevActions
    }

    public struct StepSection: Equatable, Sendable, Identifiable {
        public let kind: StepSectionKind
        public let steps: [TransformStep]
        public var id: StepSectionKind { kind }
    }

    /// The deterministic steps "+ step" can add: the kind's own actions first,
    /// then text transforms, then every other dev action so chains can cross kinds.
    public static func stepSections(for kind: ClipContentKind) -> [StepSection] {
        let suggestedActions = DevActions.actions(for: kind)
        let suggested = suggestedActions.map { TransformStep.dev($0.id) }
        let textSteps = PasteTransform.allCases.filter { $0 != .plainText }.map {
            TransformStep.text($0)
        }
        let remaining = remainingDevActionIDs(excluding: Set(suggestedActions.map(\.id)))
            .map { TransformStep.dev($0) }
        var sections: [StepSection] = []
        if !suggested.isEmpty {
            sections.append(StepSection(kind: .suggested(kind), steps: suggested))
        }
        sections.append(StepSection(kind: .text, steps: textSteps))
        if !remaining.isEmpty {
            sections.append(StepSection(kind: .moreDevActions, steps: remaining))
        }
        return sections
    }

    public static func moreDevActionsGroup(excludingKind kind: ClipContentKind) -> TransformGroup {
        let shown = Set(DevActions.actions(for: kind).map(\.id))
        let rows = remainingDevActionIDs(excluding: shown).map { TransformRow.step(.dev($0)) }
        return TransformGroup(kind: .moreDevActions, rows: rows)
    }

    private static func remainingDevActionIDs(
        excluding shown: Set<DevActions.ActionID>
    ) -> [DevActions.ActionID] {
        DevActions.ActionID.allCases.filter { !shown.contains($0) }
    }

    /// Infers the kind of an intermediate transform output for prioritizing next
    /// steps, bounded so large payloads stay responsive.
    public static func inferredKind(
        for text: String, fallbackKind: ClipContentKind
    ) -> ClipContentKind {
        guard !text.isEmpty, text.utf8.count <= 50_000 else { return fallbackKind }
        return RuleClassifier().classify(text)
    }
}
