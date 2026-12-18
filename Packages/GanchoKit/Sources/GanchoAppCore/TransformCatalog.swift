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

    @discardableResult
    public mutating func popLast() -> TransformStep? {
        guard !steps.isEmpty else { return nil }
        return steps.removeLast()
    }

    public mutating func reset() {
        steps.removeAll()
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

    /// Per-step evaluation preserving the last valid output ahead of any failure.
    public struct Evaluation: Equatable, Sendable {
        public let stepOutputs: [String]
        public let lastValidOutput: String
        public let failedStepIndex: Int?

        public var hasTransformedOutput: Bool { !stepOutputs.isEmpty }

        public var resultText: String? {
            guard failedStepIndex == nil else { return nil }
            return stepOutputs.last
        }
    }

    public enum StepAttemptFailure: Equatable, Sendable {
        case pipelineFull
        case existingStepFailed(Int)
        case stepFailed(TransformStep)
    }

    public enum StepAttemptOutcome: Equatable, Sendable {
        case applied(output: String)
        case failed(failure: StepAttemptFailure, preservedOutput: String, hadPriorSteps: Bool)
    }

    fileprivate struct EvaluationSummary {
        let completedSteps: Int
        let lastValidOutput: String
        let failedStepIndex: Int?

        var hasTransformedOutput: Bool { completedSteps > 0 }

        var resultText: String? {
            guard failedStepIndex == nil, completedSteps > 0 else { return nil }
            return lastValidOutput
        }
    }

    fileprivate func evaluateSummary(on text: String) -> EvaluationSummary {
        var current = text
        var completed = 0
        for (index, step) in steps.enumerated() {
            guard let next = try? step.apply(to: current) else {
                return EvaluationSummary(
                    completedSteps: completed, lastValidOutput: current, failedStepIndex: index)
            }
            current = next
            completed += 1
        }
        return EvaluationSummary(
            completedSteps: completed, lastValidOutput: current, failedStepIndex: nil)
    }

    public func evaluate(on text: String) -> Evaluation {
        var current = text
        var outputs: [String] = []
        outputs.reserveCapacity(steps.count)
        for (index, step) in steps.enumerated() {
            guard let next = try? step.apply(to: current) else {
                return Evaluation(
                    stepOutputs: outputs, lastValidOutput: current, failedStepIndex: index)
            }
            current = next
            outputs.append(next)
        }
        return Evaluation(stepOutputs: outputs, lastValidOutput: current, failedStepIndex: nil)
    }

    public func run(on text: String) -> Outcome {
        let evaluation = evaluateSummary(on: text)
        if let failed = evaluation.failedStepIndex {
            return .failed(stepIndex: failed)
        }
        return .text(evaluation.lastValidOutput)
    }

    /// Applies `step` to the current pipeline output and appends it only if it succeeds.
    @discardableResult
    public mutating func tryAppend(_ step: TransformStep, on source: String) -> StepAttemptOutcome {
        let evaluation = evaluateSummary(on: source)
        if let failedIndex = evaluation.failedStepIndex {
            return .failed(
                failure: .existingStepFailed(failedIndex),
                preservedOutput: evaluation.lastValidOutput,
                hadPriorSteps: evaluation.hasTransformedOutput)
        }
        guard !isFull else {
            return .failed(
                failure: .pipelineFull,
                preservedOutput: evaluation.lastValidOutput,
                hadPriorSteps: !steps.isEmpty)
        }
        guard let next = try? step.apply(to: evaluation.lastValidOutput) else {
            return .failed(
                failure: .stepFailed(step),
                preservedOutput: evaluation.lastValidOutput,
                hadPriorSteps: !steps.isEmpty)
        }
        steps.append(step)
        return .applied(output: next)
    }
}

/// Active peek transform session: chains steps onto prior output, preserves
/// the last valid result on error, and exposes step-back / reset controls.
public struct TransformPipelineSession: Equatable, Sendable {
    public enum ErrorReason: Equatable, Sendable {
        case stepFailed(TransformStep)
        case existingStepFailed(stepIndex: Int, step: TransformStep)
        case pipelineFull
    }

    public struct Snapshot: Equatable, Sendable {
        public let steps: [TransformStep]
        public let displayedOutput: String
        public let validResult: String?
        public let error: ErrorReason?
        public let errorPreservedPriorOutput: Bool
        public let isFull: Bool

        public var canStepBack: Bool { !steps.isEmpty || error != nil }
        public var canReset: Bool { !steps.isEmpty || error != nil }
    }

    public private(set) var isActive = false
    public private(set) var pipeline = TransformPipeline()
    public private(set) var attemptError: ErrorReason?
    public private(set) var attemptErrorHadPriorSteps = false

    public init() {}

    public func snapshot(on source: String) -> Snapshot {
        let evaluation = pipeline.evaluateSummary(on: source)
        let error: ErrorReason?
        let preservedPrior: Bool
        if let failedIndex = evaluation.failedStepIndex,
            pipeline.steps.indices.contains(failedIndex)
        {
            error = .existingStepFailed(
                stepIndex: failedIndex, step: pipeline.steps[failedIndex])
            preservedPrior = evaluation.hasTransformedOutput
        } else if case .existingStepFailed = attemptError {
            error = nil
            preservedPrior = false
        } else {
            error = attemptError
            preservedPrior = attemptErrorHadPriorSteps
        }
        return Snapshot(
            steps: pipeline.steps,
            displayedOutput: evaluation.lastValidOutput,
            validResult: evaluation.resultText,
            error: error,
            errorPreservedPriorOutput: preservedPrior,
            isFull: pipeline.isFull)
    }

    /// Starts a session or chains onto the active one; returns `true` when applied.
    @discardableResult
    public mutating func apply(_ step: TransformStep, on source: String) -> Bool {
        if !isActive {
            pipeline = TransformPipeline()
            attemptError = nil
            attemptErrorHadPriorSteps = false
            isActive = true
        }
        switch pipeline.tryAppend(step, on: source) {
        case .applied:
            attemptError = nil
            attemptErrorHadPriorSteps = false
            return true
        case .failed(let failure, _, let hadPriorSteps):
            attemptErrorHadPriorSteps = hadPriorSteps
            switch failure {
            case .pipelineFull:
                attemptError = .pipelineFull
            case .existingStepFailed(let index):
                let failedStep =
                    pipeline.steps.indices.contains(index) ? pipeline.steps[index] : step
                attemptError = .existingStepFailed(stepIndex: index, step: failedStep)
            case .stepFailed(let failedStep):
                attemptError = .stepFailed(failedStep)
            }
            return false
        }
    }

    public mutating func stepBack() {
        attemptError = nil
        attemptErrorHadPriorSteps = false
        pipeline.popLast()
    }

    public mutating func reset() {
        pipeline.reset()
        attemptError = nil
        attemptErrorHadPriorSteps = false
    }

    public mutating func removeStep(at index: Int) {
        pipeline.remove(at: index)
        attemptError = nil
        attemptErrorHadPriorSteps = false
    }

    public mutating func moveStep(from source: Int, to destination: Int) {
        pipeline.move(from: source, to: destination)
        attemptError = nil
        attemptErrorHadPriorSteps = false
    }

    public mutating func clearError() {
        attemptError = nil
        attemptErrorHadPriorSteps = false
    }

    public mutating func close() {
        isActive = false
        pipeline = TransformPipeline()
        attemptError = nil
        attemptErrorHadPriorSteps = false
    }
}

/// A verb of the clip itself: what the dock's buttons and their keys run.
public enum ClipVerb: String, CaseIterable, Hashable, Sendable {
    case paste
    case pastePlain = "paste-plain"
    case convert, stack, pin, board, context
    case imageText = "image-copy-text"
    case markdownLink = "markdown-link"
    case delete

    /// The dock action this verb runs; nil for the verbs only the panel lists.
    public var dockID: String? {
        switch self {
        case .markdownLink, .delete: nil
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
        self == .verb(.markdownLink) ? "md" : ""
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
    /// The clip's verbs in panel order: the dock's actions on offer, a link's
    /// Markdown copy, then Delete unless an inline edit is open.
    public static func clipGroup(
        dockIDs: [String], markdownLink: Bool, deletes: Bool = true
    ) -> TransformGroup {
        let verbs = ClipVerb.allCases.filter { verb in
            switch verb {
            case .markdownLink: markdownLink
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

    /// The deterministic steps "+ step" can add for a clip kind.
    public static func steps(for kind: ClipContentKind) -> [TransformStep] {
        stepSections(for: kind).flatMap(\.steps)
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

    /// Groups every deterministic step so kind-matched actions appear first and
    /// all DevActions remain reachable across multi-step chains.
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
