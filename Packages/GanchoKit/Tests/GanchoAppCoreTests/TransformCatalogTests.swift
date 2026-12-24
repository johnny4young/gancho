import Foundation
import GanchoAI
import GanchoKit
import Testing

@testable import GanchoAppCore

@Suite("Transform catalog and pipeline")
struct TransformCatalogTests {
    @Test("The clip's own actions come first, then text, recipes and Smart paste")
    func groupOrder() {
        let groups = TransformCatalog.groups(
            kind: .code, includesRecipes: true, smartPaste: true, modelAvailable: true,
            translationCodes: ["es"])

        #expect(groups.map(\.kind) == [.clipKind(.code), .text, .recipes, .smartPaste])
        #expect(groups[1].rows.contains(.step(.text(.plainText))) == false)
        #expect(groups[3].rows.last == .translate("es"))
    }

    @Test("Without the model only Redact PII stays in Smart paste; no rows, no group")
    func modelGate() {
        let groups = TransformCatalog.groups(
            kind: .text, includesRecipes: false, smartPaste: true, modelAvailable: false,
            translationCodes: [])
        #expect(groups.last?.rows == [.smartPaste(.redactPII)])
        #expect(!groups.contains { $0.kind == .recipes })

        let off = TransformCatalog.groups(
            kind: .color, includesRecipes: false, smartPaste: false, modelAvailable: true,
            translationCodes: [])
        #expect(!off.contains { $0.kind == .smartPaste })
    }

    @Test("Describe the change and saved prompts lead Smart paste, only when offered")
    func describeRows() {
        let groups = TransformCatalog.groups(
            kind: .text, includesRecipes: false, smartPaste: true, modelAvailable: true,
            translationCodes: [], describeChange: true, savedPrompts: ["Make it formal"])
        #expect(
            Array(groups.last?.rows.prefix(2) ?? []) == [
                .describeChange, .savedPrompt("Make it formal")
            ])

        let noModel = TransformCatalog.groups(
            kind: .text, includesRecipes: false, smartPaste: true, modelAvailable: false,
            translationCodes: [], describeChange: false, savedPrompts: ["Make it formal"])
        #expect(noModel.last?.rows == [.smartPaste(.redactPII)])
    }

    @Test("Filtering matches every word across groups and drops empty groups")
    func filtering() {
        let groups = TransformCatalog.groups(
            kind: .code, includesRecipes: true, smartPaste: false, modelAvailable: false,
            translationCodes: [])
        let title: (TransformRow) -> String = { row in
            if case .step(let step) = row { return step.title }
            return "Text recipes"
        }

        let base = TransformCatalog.matching(groups, query: "base64 ENC", title: title)
        #expect(base.flatMap(\.rows) == [.step(.dev(.base64Encode))])
        #expect(TransformCatalog.matching(groups, query: "zzz", title: title).isEmpty)
        #expect(TransformCatalog.matching(groups, query: "  ", title: title) == groups)
    }

    @Test("The clip group lists the dock's verbs in panel order, then Markdown and Delete")
    func clipVerbs() {
        let link = TransformCatalog.clipGroup(
            dockIDs: [
                "preview-paste", "preview-paste-plain", "preview-pin", "preview-board",
                "preview-stack", "preview-context"
            ], markdownLink: true)
        #expect(link.kind == .clip)
        #expect(
            link.rows == [
                .verb(.paste), .verb(.pastePlain), .verb(.stack), .verb(.pin), .verb(.board),
                .verb(.context), .verb(.markdownLink), .verb(.delete)
            ])

        let image = TransformCatalog.clipGroup(
            dockIDs: ["preview-paste", "image-copy-text"], markdownLink: false)
        #expect(image.rows == [.verb(.paste), .verb(.imageText), .verb(.delete)])
        #expect(image.rows.map(\.panelIdentifier).first == "action-row-paste")
        #expect(
            TransformRow.step(.text(.uppercase)).panelIdentifier == "transform-row-text-uppercase")
        #expect(ClipVerb.allCases.compactMap(\.dockID).contains("preview-convert"))

        let editing = TransformCatalog.clipGroup(
            dockIDs: ["preview-paste"], markdownLink: true, deletes: false)
        #expect(editing.rows == [.verb(.paste), .verb(.markdownLink)])

        let detachable = TransformCatalog.clipGroup(
            dockIDs: ["preview-paste", "preview-copy"], markdownLink: false, popOut: true)
        #expect(detachable.rows == [.verb(.paste), .verb(.copy), .verb(.popOut), .verb(.delete)])
        #expect(TransformRow.verb(.popOut).panelIdentifier == "action-row-pop-out")

        let panelHosted = TransformCatalog.clipGroup(
            dockIDs: ["preview-paste"], markdownLink: false, popOut: true, shortcuts: true)
        #expect(
            panelHosted.rows == [.verb(.paste), .verb(.popOut), .verb(.shortcuts), .verb(.delete)])
        #expect(TransformRow.verb(.shortcuts).panelIdentifier == "action-row-shortcuts")
        #expect(ClipVerb.shortcuts.dockID == nil)

        let quickURL = TransformCatalog.clipGroup(
            dockIDs: ["preview-paste"], markdownLink: true, openURL: true)
        #expect(
            quickURL.rows == [
                .verb(.paste), .verb(.openURL), .verb(.markdownLink), .verb(.delete)
            ])
        #expect(TransformRow.verb(.openURL).panelIdentifier == "action-row-open-url")
        #expect(ClipVerb.openURL.dockID == nil)

        let quickFile = TransformCatalog.clipGroup(
            dockIDs: ["preview-paste"], markdownLink: false, revealInFinder: true)
        #expect(quickFile.rows == [.verb(.paste), .verb(.revealInFinder), .verb(.delete)])
        #expect(TransformRow.verb(.revealInFinder).panelIdentifier == "action-row-reveal-in-finder")
        #expect(ClipVerb.revealInFinder.dockID == nil)
    }

    @Test("↑ and ↓ stop at the ends of the list instead of wrapping")
    func highlightClamps() {
        #expect(TransformCatalog.movedHighlight(0, by: -1, count: 5) == 0)
        #expect(TransformCatalog.movedHighlight(4, by: 1, count: 5) == 4)
        #expect(TransformCatalog.movedHighlight(2, by: 1, count: 5) == 3)
        #expect(TransformCatalog.movedHighlight(2, by: -1, count: 5) == 1)
        #expect(TransformCatalog.movedHighlight(3, by: 1, count: 0) == 0)
    }

    @Test("↑ and ↓ step over rows that can't run and stay put when none is ahead")
    func highlightSkipsDisabledRows() {
        let enabled: Set = [0, 1, 4]
        let isEnabled = { enabled.contains($0) }
        #expect(TransformCatalog.movedHighlight(1, by: 1, count: 5, isEnabled: isEnabled) == 4)
        #expect(TransformCatalog.movedHighlight(4, by: -1, count: 5, isEnabled: isEnabled) == 1)
        #expect(TransformCatalog.movedHighlight(4, by: 1, count: 5, isEnabled: isEnabled) == 4)
        #expect(TransformCatalog.movedHighlight(0, by: -1, count: 5, isEnabled: isEnabled) == 0)
        #expect(TransformCatalog.movedHighlight(0, by: 1, count: 3) { $0 == 0 } == 0)
    }

    @Test("The filter covers clip verbs, and md or mark lead with the Markdown link")
    func filteringClipVerbs() {
        let groups =
            [
                TransformCatalog.clipGroup(
                    dockIDs: ["preview-paste", "preview-pin"], markdownLink: true)
            ]
            + TransformCatalog.groups(
                kind: .url, includesRecipes: false, smartPaste: false, modelAvailable: false,
                translationCodes: [])
        let title: (TransformRow) -> String = { row in
            switch row {
            case .verb(.markdownLink): "Copy as Markdown link"
            case .verb(let verb): verb.rawValue
            case .step(let step): step.title
            default: ""
            }
        }

        for query in ["md", "mark", "MARKDOWN link"] {
            let rows = TransformCatalog.matching(groups, query: query, title: title)
                .flatMap(\.rows)
            #expect(rows.first == .verb(.markdownLink), "\(query)")
        }
        let pin = TransformCatalog.matching(groups, query: "pin", title: title)
        #expect(pin.map(\.kind) == [.clip])
        #expect(pin.first?.rows == [.verb(.pin)])

        let popOutGroups = [
            TransformCatalog.clipGroup(
                dockIDs: ["preview-paste"], markdownLink: false, popOut: true)
        ]
        for query in ["detach", "float", "window", "separar", "flotante", "ventana"] {
            let matches = TransformCatalog.matching(popOutGroups, query: query) { row in
                row == .verb(.popOut) ? "Pop out" : ""
            }
            #expect(matches.flatMap(\.rows) == [.verb(.popOut)], "\(query)")
        }

        let quickOpenGroups = [
            TransformCatalog.clipGroup(
                dockIDs: ["preview-paste"], markdownLink: false, openURL: true,
                revealInFinder: true)
        ]
        for query in ["browser", "navegador"] {
            let matches = TransformCatalog.matching(quickOpenGroups, query: query) { row in
                row == .verb(.openURL) ? "Open in browser" : ""
            }
            #expect(matches.flatMap(\.rows) == [.verb(.openURL)], "\(query)")
        }
        for query in ["finder", "carpeta"] {
            let matches = TransformCatalog.matching(quickOpenGroups, query: query) { row in
                row == .verb(.revealInFinder) ? "Reveal in Finder" : ""
            }
            #expect(matches.flatMap(\.rows) == [.verb(.revealInFinder)], "\(query)")
        }
    }

    @Test("A pipeline runs its steps in order and caps at eight")
    func pipelineRuns() {
        var pipeline = TransformPipeline()
        pipeline.append(.text(.trimmed))
        pipeline.append(.text(.uppercase))
        pipeline.append(.dev(.base64Encode))

        #expect(pipeline.run(on: "  hi  ") == .text(Data("HI".utf8).base64EncodedString()))

        for _ in 0..<10 { pipeline.append(.text(.lowercase)) }
        #expect(pipeline.steps.count == TransformPipeline.maximumSteps)
        #expect(pipeline.isFull)
    }

    @Test("A step that can't transform its input names its position")
    func pipelineFailure() {
        let pipeline = TransformPipeline(steps: [.text(.trimmed), .dev(.jsonUnescape)])
        #expect(pipeline.run(on: "not a json string") == .failed(stepIndex: 1))
    }

    @Test("Steps move and remove by position")
    func pipelineEditing() {
        var pipeline = TransformPipeline(steps: [
            .text(.trimmed), .text(.uppercase), .dev(.base64Encode)
        ])
        pipeline.move(from: 2, to: 0)
        #expect(pipeline.steps == [.dev(.base64Encode), .text(.trimmed), .text(.uppercase)])
        pipeline.remove(at: 1)
        pipeline.remove(at: 9)
        #expect(pipeline.steps == [.dev(.base64Encode), .text(.uppercase)])
    }

    @Test("Multi-step DevActions chain output of each step into the next")
    func multiStepDevActionChains() throws {
        let jsonInput = #"{"b":2,"a":1}"#
        let encodedJSON = Data(jsonInput.utf8).base64EncodedString()
        let pretty = TransformPipeline(steps: [.dev(.base64Decode), .dev(.jsonPretty)])
        guard case .text(let prettyOutput) = pretty.run(on: encodedJSON) else {
            Issue.record("Expected pretty-printed JSON output")
            return
        }
        let bRange = try #require(prettyOutput.range(of: "\"b\": 2"))
        let aRange = try #require(prettyOutput.range(of: "\"a\": 1"))
        #expect(bRange.lowerBound < aRange.lowerBound)

        let unescape = TransformPipeline(steps: [.dev(.urlDecode), .dev(.jsonUnescape)])
        #expect(unescape.run(on: "%22line1%5Cnline2%22") == .text("line1\nline2"))

        let doubleEncoded = Data(encodedJSON.utf8).base64EncodedString()
        let twice = TransformPipeline(steps: [
            .dev(.base64Decode), .dev(.base64Decode), .dev(.jsonPretty)
        ])
        #expect(twice.run(on: doubleEncoded) == .text(prettyOutput))
    }

    @Test("Evaluate keeps the last valid output ahead of the first failing step")
    func evaluationPreservesValidPrefix() {
        let source = Data(#"{"a":1}"#.utf8).base64EncodedString()
        var pipeline = TransformPipeline(steps: [
            .dev(.base64Decode), .dev(.decodeJWT), .dev(.jsonPretty)
        ])
        #expect(
            pipeline.evaluate(on: source)
                == .init(lastValidOutput: #"{"a":1}"#, failedStepIndex: 1))
        #expect(pipeline.run(on: source) == .failed(stepIndex: 1))

        pipeline.move(from: 1, to: 2)
        let moved = pipeline.evaluate(on: source)
        #expect(moved.lastValidOutput.contains("\"a\": 1"))
        #expect(moved.failedStepIndex == 2)

        pipeline.remove(at: 2)
        #expect(pipeline.evaluate(on: source).failedStepIndex == nil)
        #expect(TransformPipeline().evaluate(on: source).lastValidOutput == source)
    }

    @Test("A new step replaces the failing step, so the chain runs again")
    func chainReplacesFailingStep() {
        let source = Data(#"{"a":1}"#.utf8).base64EncodedString()
        var pipeline = TransformPipeline(steps: [.dev(.base64Decode), .dev(.decodeJWT)])
        let replaced = pipeline.chain(.dev(.jsonPretty), on: source)
        #expect(replaced)
        #expect(pipeline.steps == [.dev(.base64Decode), .dev(.jsonPretty)])
        guard case .text(let pretty) = pipeline.run(on: source) else {
            Issue.record("Expected the chain to run")
            return
        }
        #expect(pretty.contains("\"a\": 1"))
    }

    @Test("A full chain takes no step unless one fails")
    func fullChainTakesNoStep() {
        let full = Array(
            repeating: TransformStep.text(.trimmed), count: TransformPipeline.maximumSteps)
        var pipeline = TransformPipeline(steps: full)
        let chain = TransformChain(pipeline: pipeline, source: " a ", sourceKind: .text)
        #expect(!chain.acceptsStep)
        let overflowed = pipeline.chain(.text(.uppercase), on: " a ")
        #expect(!overflowed)
        #expect(pipeline.steps == full)

        var failing = TransformPipeline(steps: Array(full.dropLast()) + [.dev(.decodeJWT)])
        #expect(TransformChain(pipeline: failing, source: " a ", sourceKind: .text).acceptsStep)
        let swapped = failing.chain(.text(.uppercase), on: " a ")
        #expect(swapped)
        #expect(failing.run(on: " a ") == .text("A"))
    }

    @Test("A chain evaluates once and suggests for its output's kind")
    func chainSnapshot() {
        let source = Data(#"{"a":1}"#.utf8).base64EncodedString()
        let empty = TransformChain(pipeline: TransformPipeline(), source: source, sourceKind: .text)
        #expect(empty.outputKind == .text)
        #expect(empty.result == nil)

        let decoded = TransformChain(
            pipeline: TransformPipeline(steps: [.dev(.base64Decode)]), source: source,
            sourceKind: .text)
        #expect(decoded.outputKind == .json)
        #expect(decoded.result == #"{"a":1}"#)

        let failing = TransformChain(
            pipeline: TransformPipeline(steps: [.dev(.base64Decode), .dev(.decodeJWT)]),
            source: source, sourceKind: .text)
        #expect(failing.result == nil)
        #expect(failing.evaluation.lastValidOutput == #"{"a":1}"#)
    }

    @Test("The chain memo never serves a stale chain")
    func chainMemoTracksInputs() {
        let memo = TransformChainMemo()
        let decode = TransformPipeline(steps: [.dev(.base64Decode)])
        let first = Data("one".utf8).base64EncodedString()
        let second = Data("two".utf8).base64EncodedString()
        #expect(memo.chain(decode, source: first, sourceKind: .text).result == "one")
        #expect(memo.chain(decode, source: first, sourceKind: .text).result == "one")
        #expect(memo.chain(decode, source: second, sourceKind: .text).result == "two")
        let upper = TransformPipeline(steps: [.dev(.base64Decode), .text(.uppercase)])
        #expect(memo.chain(upper, source: second, sourceKind: .text).result == "TWO")
        #expect(
            memo.chain(TransformPipeline(), source: second, sourceKind: .url).outputKind == .url)
    }

    @Test("All DevActions and text transforms remain reachable while prioritizing inferred kind")
    func stepSectionsAndInferredKind() {
        #expect(TransformCatalog.inferredKind(for: #"{"a":1}"#, fallbackKind: .text) == .json)
        #expect(TransformCatalog.inferredKind(for: "", fallbackKind: .url) == .url)
        let hugeJSON = #"{"a":""# + String(repeating: "a", count: 60_000) + #""}"#
        #expect(TransformCatalog.inferredKind(for: hugeJSON, fallbackKind: .code) == .code)

        let expectedTextSteps = Set(
            PasteTransform.allCases.filter { $0 != .plainText }.map(TransformStep.text))
        for kind in ClipContentKind.allCases {
            let sections = TransformCatalog.stepSections(for: kind)
            let devSteps = sections.flatMap(\.steps).compactMap { step -> DevActions.ActionID? in
                guard case .dev(let id) = step else { return nil }
                return id
            }
            #expect(Set(devSteps).count == DevActions.ActionID.allCases.count)
            #expect(devSteps.count == DevActions.ActionID.allCases.count)

            let textSteps = Set(
                sections.flatMap(\.steps).filter {
                    if case .text = $0 { return true }
                    return false
                })
            #expect(textSteps == expectedTextSteps)

            let kindDevList = DevActions.actions(for: kind).map(\.id)
            if !kindDevList.isEmpty {
                #expect(sections.first?.kind == .suggested(kind))
                #expect(sections.first?.steps == kindDevList.map(TransformStep.dev))
            }

            let extra = TransformCatalog.moreDevActionsGroup(excludingKind: kind)
            let kindDev = Set(kindDevList)
            let extraIDs = extra.rows.compactMap { row -> DevActions.ActionID? in
                guard case .step(.dev(let id)) = row else { return nil }
                return id
            }
            #expect(extraIDs.count == Set(extraIDs).count)
            #expect(Set(extraIDs).isDisjoint(with: kindDev))
            #expect(Set(extraIDs).union(kindDev) == Set(DevActions.ActionID.allCases))
        }
    }

    @Test("Evaluate enforces the recipe byte cap on inputs and expanding chains")
    func evaluationEnforcesByteCap() {
        let oversized = String(repeating: "a", count: TextRecipeExecutor.maximumUTF8Bytes + 1)
        let inputCapped = TransformPipeline(steps: [.text(.uppercase)]).evaluate(on: oversized)
        #expect(inputCapped.failedStepIndex == 0)
        #expect(inputCapped.lastValidOutput == oversized)

        // Repeated caseConvert multiplies output by ~6x per step.
        let expandingSource = String(repeating: "alpha beta ", count: 100)
        let chain = TransformPipeline(
            steps: Array(
                repeating: TransformStep.dev(.caseConvert),
                count: TransformPipeline.maximumSteps))
        let result = chain.evaluate(on: expandingSource)
        #expect(result.failedStepIndex != nil)
        #expect(result.lastValidOutput.utf8.count <= TextRecipeExecutor.maximumUTF8Bytes)
    }
}
