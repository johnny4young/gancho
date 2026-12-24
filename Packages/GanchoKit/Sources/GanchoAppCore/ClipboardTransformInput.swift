import ClipboardCore
import Foundation
import GanchoAI
import GanchoKit

/// What ⌃⌘V and a recipe shortcut may read from the clipboard: plain text
/// only, never a protected copy or a detected secret, within the recipe limit.
public enum ClipboardTransformInput {
    public enum Outcome: Equatable, Sendable {
        case text(String)
        case refused(Refusal)
    }

    public enum Refusal: Equatable, Sendable {
        case protectedType, noText, secret, tooLarge, changed
    }

    /// Checks `captureVeto` before invoking `readString`, then re-checks
    /// `changeCount` and `types` after reading so a concurrent swap never
    /// reads a protected pasteboard or misattributes text.
    /// `exceptions` carries only what the user marked "Not a secret"
    /// (`SecretDetectionPolicy.exceptionsOnly`); disabled categories never relax this gate.
    public static func readText(
        changeCount: () -> Int,
        types: () -> Set<String>,
        readString: () -> String?,
        exceptions: SecretDetectionPolicy = .default
    ) -> Outcome {
        let beforeCount = changeCount()
        let beforeTypes = types()
        guard SensitivePasteboardTypes.allowsInternalRead(types: beforeTypes) else {
            return .refused(.protectedType)
        }
        let text = readString()
        let afterCount = changeCount()
        let afterTypes = types()
        return evaluate(
            types: beforeTypes.union(afterTypes),
            text: text,
            changed: afterCount != beforeCount, exceptions: exceptions)
    }

    /// `changed` is true when the clipboard's change count moved while it was
    /// read: the types checked may not describe the text that came back.
    public static func evaluate(
        types: Set<String>, text: String?, changed: Bool = false,
        exceptions: SecretDetectionPolicy = .default
    ) -> Outcome {
        guard !changed else { return .refused(.changed) }
        guard SensitivePasteboardTypes.allowsInternalRead(types: types) else {
            return .refused(.protectedType)
        }
        guard let text, !text.isEmpty else { return .refused(.noText) }
        guard text.utf8.count <= TextRecipeExecutor.maximumUTF8Bytes else {
            return .refused(.tooLarge)
        }
        // A JWT or another always-masked kind stays out, as it does in the peek.
        guard !SensitiveDataDetector().shouldConceal(text, policy: exceptions.exceptionsOnly)
        else { return .refused(.secret) }
        return .text(text)
    }

    /// A clip's text for a snippet's clipboard placeholder, held to the live
    /// clipboard's bar: a stored flag can be stale after sync or an older version.
    /// A merged clip is refused when any of its `parts` would be.
    public static func historyValue(
        _ text: String?, parts: ClipParts?, exceptions: SecretDetectionPolicy = .default
    ) -> String? {
        guard case .text(let value) = evaluate(types: [], text: text, exceptions: exceptions)
        else { return nil }
        let detector = SensitiveDataDetector()
        let holdsSecret = (parts?.split(value) ?? []).contains {
            detector.shouldConceal($0, policy: exceptions.exceptionsOnly)
        }
        return holdsSecret ? nil : value
    }
}

/// The transform ⌃⌘V repeats: the last pipeline or recipe that delivered a
/// result, stored as recipe action ids, never as content.
public struct LastTransform: Equatable, Sendable {
    public static let defaultsKey = "last-transform-steps"
    public let actionIDs: [String]

    public init(actionIDs: [String]) {
        self.actionIDs = Array(actionIDs.prefix(TextRecipe.maximumSteps))
    }

    public static func load(from defaults: UserDefaults) -> LastTransform? {
        guard let ids = defaults.stringArray(forKey: defaultsKey), !ids.isEmpty else { return nil }
        return LastTransform(actionIDs: ids)
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(actionIDs, forKey: Self.defaultsKey)
    }

    /// A runnable recipe; validation still rejects unknown ids at run time.
    public var recipe: TextRecipe {
        TextRecipe(
            name: "Last transform", steps: actionIDs.map { TextActionStep(actionID: $0) })
    }
}
