import Testing

@testable import GanchoAppCore

@Suite("FindingSelection — Not a secret checklist")
struct FindingSelectionTests {
    private func finding(_ id: String, alone: Bool) -> FindingSelection.Finding {
        .init(
            id: id, primaryCategory: alone ? .awsAccessKey : .pemPrivateKey, categories: [],
            lines: [1], allowsFragmentException: alone)
    }

    @Test("A fixed-header finding is selectable only while every other finding is checked")
    func fixedHeaderNeedsTheRest() {
        let pem = finding("pem", alone: false)
        let aws = finding("aws", alone: true)
        let all = [pem, aws]
        var selection = FindingSelection()
        #expect(!selection.canConfirm(all))

        selection.toggle(pem, among: all)
        #expect(selection.ids.isEmpty)

        selection.toggle(aws, among: all)
        #expect(selection.canConfirm(all) && !selection.isFull(of: all))

        selection.toggle(pem, among: all)
        #expect(selection.isFull(of: all))

        selection.toggle(aws, among: all)
        #expect(selection.ids.isEmpty, "unchecking a finding must uncheck the fixed header too")
    }

    @Test("Fixed headers alone confirm only when all of them are checked")
    func onlyFixedHeaders() {
        let all = [finding("pem", alone: false), finding("pgp", alone: false)]
        var selection = FindingSelection()
        selection.toggle(all[0], among: all)
        #expect(selection.needsEveryFinding(of: all) && !selection.canConfirm(all))
        selection.toggle(all[1], among: all)
        #expect(selection.canConfirm(all) && !selection.needsEveryFinding(of: all))
    }

    @Test("Checking one fixed header of several asks for the rest instead of dropping it")
    func fixedHeaderIsNeverSilentlyDropped() {
        let all = [
            finding("aws", alone: true), finding("pem", alone: false), finding("pgp", alone: false)
        ]
        var selection = FindingSelection()
        selection.toggle(all[0], among: all)
        selection.toggle(all[1], among: all)
        #expect(selection.needsEveryFinding(of: all) && !selection.canConfirm(all))
        selection.toggle(all[2], among: all)
        #expect(selection.canConfirm(all))
    }
}
