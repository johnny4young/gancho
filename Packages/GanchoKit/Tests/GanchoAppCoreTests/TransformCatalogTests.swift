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
    func multiStepDevActionChains() {
        let jsonInput = #"{"b":2,"a":1}"#
        let encodedJSON = Data(jsonInput.utf8).base64EncodedString()
        var jsonPipeline = TransformPipeline()
        let decodedStep = jsonPipeline.tryAppend(.dev(.base64Decode), on: encodedJSON)
        #expect(decodedStep == .applied(output: jsonInput))
        let prettyOutcome = jsonPipeline.tryAppend(.dev(.jsonPretty), on: encodedJSON)
        guard case .applied(let prettyOutput) = prettyOutcome else {
            Issue.record("Expected pretty-printed JSON output")
            return
        }
        #expect(prettyOutput.contains("\n"))
        #expect(prettyOutput.contains("\"a\" : 1"))
        #expect(jsonPipeline.steps == [.dev(.base64Decode), .dev(.jsonPretty)])

        let urlEncodedJSONString = "%22line1%5Cnline2%22"
        var unescapePipeline = TransformPipeline()
        let urlDecoded = unescapePipeline.tryAppend(.dev(.urlDecode), on: urlEncodedJSONString)
        #expect(urlDecoded == .applied(output: #""line1\nline2""#))
        let unescaped = unescapePipeline.tryAppend(.dev(.jsonUnescape), on: urlEncodedJSONString)
        #expect(unescaped == .applied(output: "line1\nline2"))

        let doubleEncoded = Data(encodedJSON.utf8).base64EncodedString()
        var doubleBase64 = TransformPipeline()
        let firstDecode = doubleBase64.tryAppend(.dev(.base64Decode), on: doubleEncoded)
        #expect(firstDecode == .applied(output: encodedJSON))
        let secondDecode = doubleBase64.tryAppend(.dev(.base64Decode), on: doubleEncoded)
        #expect(secondDecode == .applied(output: jsonInput))
        let thirdPretty = doubleBase64.tryAppend(.dev(.jsonPretty), on: doubleEncoded)
        #expect(thirdPretty == .applied(output: prettyOutput))
    }

    @Test("Failed append preserves prior valid steps and output, and popLast/reset unwind cleanly")
    func pipelineErrorRecoveryAndUnwind() {
        let source = Data(#"{"a":1}"#.utf8).base64EncodedString()
        var pipeline = TransformPipeline()
        _ = pipeline.tryAppend(.dev(.base64Decode), on: source)
        let firstOutput = #"{"a":1}"#

        let failed = pipeline.tryAppend(.dev(.decodeJWT), on: source)
        #expect(
            failed
                == .failed(
                    failure: .stepFailed(.dev(.decodeJWT)),
                    preservedOutput: firstOutput,
                    hadPriorSteps: true))
        #expect(pipeline.steps == [.dev(.base64Decode)])
        #expect(pipeline.run(on: source) == .text(firstOutput))

        _ = pipeline.tryAppend(.dev(.jsonPretty), on: source)
        #expect(pipeline.steps.count == 2)
        let popped = pipeline.popLast()
        #expect(popped == .dev(.jsonPretty))
        #expect(pipeline.steps == [.dev(.base64Decode)])
        #expect(pipeline.run(on: source) == .text(firstOutput))

        pipeline.reset()
        #expect(pipeline.isEmpty)
        let emptyPop = pipeline.popLast()
        #expect(emptyPop == nil)
    }

    @Test("Appending past maximumSteps fails without altering the full chain")
    func tryAppendRespectsMaximumSteps() {
        var pipeline = TransformPipeline()
        for _ in 0..<TransformPipeline.maximumSteps {
            let outcome = pipeline.tryAppend(.text(.trimmed), on: " hello ")
            #expect(outcome == .applied(output: "hello"))
        }
        let overflow = pipeline.tryAppend(.text(.uppercase), on: " hello ")
        #expect(
            overflow
                == .failed(
                    failure: .pipelineFull, preservedOutput: "hello", hadPriorSteps: true))
        #expect(
            pipeline.steps
                == Array(repeating: .text(.trimmed), count: TransformPipeline.maximumSteps)
        )
    }

    @Test("Evaluate preserves prefix outputs even when a reordered middle or trailing step fails")
    func evaluationPreservesValidPrefix() {
        let source = Data(#"{"a":1}"#.utf8).base64EncodedString()
        var pipeline = TransformPipeline(steps: [
            .dev(.base64Decode), .dev(.decodeJWT), .dev(.jsonPretty)
        ])
        let evaluation = pipeline.evaluate(on: source)
        #expect(evaluation.stepOutputs == [#"{"a":1}"#])
        #expect(evaluation.lastValidOutput == #"{"a":1}"#)
        #expect(evaluation.failedStepIndex == 1)
        #expect(evaluation.resultText == nil)

        pipeline.move(from: 1, to: 2)
        #expect(pipeline.steps == [.dev(.base64Decode), .dev(.jsonPretty), .dev(.decodeJWT)])
        let moved = pipeline.evaluate(on: source)
        #expect(moved.stepOutputs.count == 2)
        #expect(moved.stepOutputs[1].contains("\"a\" : 1"))
        #expect(moved.failedStepIndex == 2)
    }

    @Test("TransformPipelineSession tracks chaining, step-back, reset, and error recovery")
    func sessionLifecycle() {
        let source = Data(#"{"a":1}"#.utf8).base64EncodedString()
        var session = TransformPipelineSession()
        #expect(!session.isActive)

        let rootApplied = session.apply(.dev(.decodeJWT), on: "plain text")
        #expect(!rootApplied)
        #expect(session.isActive)
        let rootError = session.snapshot(on: "plain text")
        #expect(rootError.steps.isEmpty)
        #expect(rootError.displayedOutput == "plain text")
        #expect(rootError.validResult == nil)
        #expect(rootError.error == .stepFailed(.dev(.decodeJWT)))
        #expect(!rootError.errorPreservedPriorOutput)
        #expect(rootError.canReset)

        session.close()
        #expect(!session.isActive)

        let firstApplied = session.apply(.dev(.base64Decode), on: source)
        let secondApplied = session.apply(.dev(.jsonPretty), on: source)
        #expect(firstApplied)
        #expect(secondApplied)
        let chained = session.snapshot(on: source)
        #expect(chained.steps == [.dev(.base64Decode), .dev(.jsonPretty)])
        #expect(chained.error == nil)
        let expectedPretty = chained.validResult
        #expect(expectedPretty?.contains("\"a\" : 1") == true)

        let invalidApplied = session.apply(.dev(.decodeJWT), on: source)
        #expect(!invalidApplied)
        let afterError = session.snapshot(on: source)
        #expect(afterError.steps == [.dev(.base64Decode), .dev(.jsonPretty)])
        #expect(afterError.validResult == expectedPretty)
        #expect(afterError.displayedOutput == expectedPretty)
        #expect(afterError.error == .stepFailed(.dev(.decodeJWT)))
        #expect(afterError.errorPreservedPriorOutput)

        session.clearError()
        #expect(session.snapshot(on: source).error == nil)

        let secondInvalid = session.apply(.dev(.decodeJWT), on: source)
        #expect(!secondInvalid)
        #expect(session.snapshot(on: source).error == .stepFailed(.dev(.decodeJWT)))

        session.stepBack()
        let backed = session.snapshot(on: source)
        #expect(backed.error == nil)
        #expect(backed.steps == [.dev(.base64Decode)])
        #expect(backed.validResult == #"{"a":1}"#)

        // A cached existing-step failure from an incompatible source must not stick
        // once snapshot evaluates against a compatible source.
        let incompatible = session.apply(.dev(.jsonPretty), on: "not-base64!!!")
        #expect(!incompatible)
        #expect(
            session.snapshot(on: "not-base64!!!").error
                == .existingStepFailed(stepIndex: 0, step: .dev(.base64Decode)))
        let recovered = session.snapshot(on: source)
        #expect(recovered.error == nil)
        #expect(recovered.validResult == #"{"a":1}"#)

        session.reset()
        let reset = session.snapshot(on: source)
        #expect(session.isActive)
        #expect(reset.steps.isEmpty)
        #expect(reset.validResult == nil)
        #expect(reset.displayedOutput == source)
        #expect(!reset.canReset)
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
}
