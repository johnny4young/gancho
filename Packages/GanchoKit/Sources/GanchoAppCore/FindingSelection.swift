/// Checked rows of the "Not a secret" checklist, shared by both apps. A finding
/// that cannot be allowed on its own is selectable only once every other one is.
public struct FindingSelection: Sendable, Equatable {
    public typealias Finding = ClipSecretDemotionController.FindingSummary

    public private(set) var ids: Set<String> = []

    public init() {}

    public func isFull(of findings: [Finding]) -> Bool {
        !findings.isEmpty && findings.allSatisfy { ids.contains($0.id) }
    }

    public func canConfirm(_ findings: [Finding]) -> Bool {
        let chosen = findings.filter { ids.contains($0.id) }
        return !chosen.isEmpty
            && (chosen.count == findings.count || chosen.allSatisfy(\.allowsFragmentException))
    }

    /// True when the checked findings can only be allowed together with the rest.
    public func needsEveryFinding(of findings: [Finding]) -> Bool {
        !ids.isEmpty && !canConfirm(findings)
    }

    public func canSelect(_ finding: Finding, among findings: [Finding]) -> Bool {
        finding.allowsFragmentException
            || findings.allSatisfy { !$0.allowsFragmentException || ids.contains($0.id) }
    }

    public mutating func toggle(_ finding: Finding, among findings: [Finding]) {
        guard canSelect(finding, among: findings) else { return }
        if ids.remove(finding.id) == nil {
            ids.insert(finding.id)
        } else {
            ids.subtract(findings.filter { !canSelect($0, among: findings) }.map(\.id))
        }
    }
}
