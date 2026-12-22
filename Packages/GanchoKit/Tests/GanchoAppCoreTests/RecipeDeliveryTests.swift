import ClipboardCore
import Foundation
import GanchoAI
import GanchoKit
import Testing

@testable import GanchoAppCore

@Suite("Recipe steps, saved pipelines and clipboard input")
struct RecipeDeliveryTests {
    @Test("Recipe dev steps mirror DevActions, ids and titles")
    func devDescriptorsMirrorDevActions() {
        let dev = TextActionCatalog.descriptors.filter {
            $0.id.hasPrefix(TextActionCatalog.devPrefix)
        }
        #expect(dev.map(\.id) == DevActions.ActionID.allCases.map { "dev.\($0.rawValue)" })
        #expect(
            dev.map(\.title) == DevActions.ActionID.allCases.map { DevActions.action($0).title })
    }

    @Test("A history clip for a snippet meets the live clipboard's bar, whatever its flags")
    func historyValueIsChecked() {
        #expect(ClipboardTransformInput.historyValue("plain text", parts: nil) == "plain text")
        #expect(ClipboardTransformInput.historyValue(nil, parts: nil) == nil)
        #expect(ClipboardTransformInput.historyValue("", parts: nil) == nil)
        #expect(
            ClipboardTransformInput.historyValue(
                "token ghp_" + String(repeating: "a", count: 36), parts: nil)
                == nil)
        #expect(
            ClipboardTransformInput.historyValue(
                String(repeating: "a", count: TextRecipeExecutor.maximumUTF8Bytes + 1), parts: nil)
                == nil)
    }

    @Test("The transform gate honors Not a secret, never a disabled category")
    func transformGateHonorsOnlyExceptions() throws {
        let text = "DB_PASSWORD=Sup3r$ecret!"
        let key = try #require(SecretExceptionKey.random())
        var policy = SecretDetectionPolicy(exceptionKey: key)
        policy.setGroup(.passwords, enabled: false)
        policy.setGroup(.creditCards, enabled: false)
        #expect(ClipboardTransformInput.historyValue(text, parts: nil, exceptions: policy) == nil)
        #expect(
            ClipboardTransformInput.historyValue(
                "4111 1111 1111 1111", parts: nil, exceptions: policy) == nil)
        policy.allow(fullText: text)
        #expect(ClipboardTransformInput.historyValue(text, parts: nil, exceptions: policy) == text)
    }

    @Test("A saved pipeline is a valid recipe that runs the same steps")
    func pipelineSavesAsRecipe() async throws {
        let pipeline = TransformPipeline(steps: [.text(.trimmed), .dev(.base64Encode)])
        let recipe = pipeline.recipe(named: "Encode")

        try recipe.validate()
        #expect(recipe.steps.map(\.actionID) == ["transform.trimmed", "dev.base64Encode"])
        let output = try await TextRecipeExecutor().run(recipe, on: "  hi  ")
        #expect(.text(output) == pipeline.run(on: "  hi  "))
        #expect(
            recipe.steps.compactMap { TransformStep(recipeActionID: $0.actionID) } == pipeline.steps
        )
        #expect(TransformStep(recipeActionID: "redact-pii") == nil)
    }

    @Test("Protected types, empty text, secrets and oversize text are refused")
    func clipboardGate() {
        #expect(
            ClipboardTransformInput.evaluate(
                types: [SensitivePasteboardTypes.concealed], text: "x") == .refused(.protectedType))
        #expect(ClipboardTransformInput.evaluate(types: [], text: nil) == .refused(.noText))
        #expect(
            ClipboardTransformInput.evaluate(types: [], text: "AKIAIOSFODNN7EXAMPLE")
                == .refused(.secret))
        let huge = String(repeating: "a", count: TextRecipeExecutor.maximumUTF8Bytes + 1)
        #expect(ClipboardTransformInput.evaluate(types: [], text: huge) == .refused(.tooLarge))
        #expect(
            ClipboardTransformInput.evaluate(types: [], text: "hola", changed: false)
                == .text("hola"))
        #expect(
            ClipboardTransformInput.evaluate(types: [], text: "hola", changed: true)
                == .refused(.changed))
        #expect(
            ClipboardTransformInput.evaluate(types: ["public.utf8-plain-text"], text: "hola")
                == .text("hola"))
    }

    @Test("readText checks captureVeto before invoking readString and re-checks after reading")
    func readTextVetoBeforeReadAndPostCheck() {
        for veto in SensitivePasteboardTypes.captureVeto {
            var readCalls = 0
            let outcome = ClipboardTransformInput.readText(
                changeCount: { 10 },
                types: { ["public.utf8-plain-text", veto] },
                readString: {
                    readCalls += 1
                    return "secret"
                })
            #expect(outcome == .refused(.protectedType))
            #expect(readCalls == 0, "readString must never be called when \(veto) is present")
        }

        // Concurrent changeCount bump during readString is refused as .changed.
        var count = 1
        let changed = ClipboardTransformInput.readText(
            changeCount: { count },
            types: { ["public.utf8-plain-text"] },
            readString: {
                count += 1
                return "hola"
            })
        #expect(changed == .refused(.changed))

        // Post-read veto marker appearing even without a count change is refused.
        var typeReads = 0
        let lateVeto = ClipboardTransformInput.readText(
            changeCount: { 1 },
            types: {
                typeReads += 1
                return typeReads == 1
                    ? ["public.utf8-plain-text"]
                    : ["public.utf8-plain-text", SensitivePasteboardTypes.transient]
            },
            readString: { "hola" })
        #expect(lateVeto == .refused(.protectedType))

        // Clean read returns the text.
        let clean = ClipboardTransformInput.readText(
            changeCount: { 5 },
            types: { ["public.utf8-plain-text"] },
            readString: { "hola" })
        #expect(clean == .text("hola"))
    }

    @Test("readText allows Gancho's non-concealed paste-backs while refusing self-written secrets")
    func readTextSelfWriteExemption() {
        let selfPasteBack = ClipboardTransformInput.readText(
            changeCount: { 6 },
            types: {
                [
                    "public.utf8-plain-text",
                    SensitivePasteboardTypes.selfWrite,
                    SensitivePasteboardTypes.transient,
                    SensitivePasteboardTypes.autoGenerated
                ]
            },
            readString: { "pasted text" })
        #expect(selfPasteBack == .text("pasted text"))

        var secretReadCalls = 0
        let selfSecret = ClipboardTransformInput.readText(
            changeCount: { 7 },
            types: {
                [
                    "public.utf8-plain-text",
                    SensitivePasteboardTypes.selfWrite,
                    SensitivePasteboardTypes.concealed,
                    SensitivePasteboardTypes.transient,
                    SensitivePasteboardTypes.autoGenerated
                ]
            },
            readString: {
                secretReadCalls += 1
                return "secret"
            })
        #expect(selfSecret == .refused(.protectedType))
        #expect(secretReadCalls == 0)
    }

    @Test("A JWT the secret detector misses still stays out, as in the peek")
    func maskedKindsStayOut() throws {
        // Built at run time so no token literal sits in the source. Longer than the
        // password heuristic's 64-character band, like a real token.
        let segment: (String) -> String = {
            Data($0.utf8).base64EncodedString()
                .replacingOccurrences(of: "=", with: "")
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
        }
        let jwt = [
            segment(#"{"alg":"HS256","typ":"JWT"}"#), segment(#"{"sub":"1234567890"}"#),
            segment("synthetic")
        ].joined(separator: ".")
        try #require(SensitiveDataDetector().detect(jwt) == nil)
        try #require(RuleClassifier().classify(jwt) == .jwt)
        #expect(ClipboardTransformInput.evaluate(types: [], text: jwt) == .refused(.secret))
    }

    @Test("The last transform keeps ids only, round-trips and caps at eight")
    func lastTransform() throws {
        let defaults = try #require(UserDefaults(suiteName: "last-transform-\(UUID().uuidString)"))
        #expect(LastTransform.load(from: defaults) == nil)
        LastTransform(actionIDs: Array(repeating: "transform.trimmed", count: 12)).save(
            to: defaults)
        let loaded = try #require(LastTransform.load(from: defaults))
        #expect(loaded.actionIDs.count == TextRecipe.maximumSteps)
        try loaded.recipe.validate()
    }
}
