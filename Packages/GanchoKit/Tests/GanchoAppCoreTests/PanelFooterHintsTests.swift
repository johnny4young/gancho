import GanchoKit
import Testing

@testable import GanchoAppCore

@Suite("Panel footer — situational hints and actionable visibility")
struct PanelFooterHintsTests {
    private func state(
        actionPanel: Bool = false, stack: Bool = false, historyEmpty: Bool = false,
        narrowed: Bool = false, listIsEmpty: Bool = false
    ) -> PanelFooterState {
        .resolve(
            actionPanelIsOpen: actionPanel, stackIsOpen: stack, historyEmpty: historyEmpty,
            narrowed: narrowed, listIsEmpty: listIsEmpty)
    }

    @Test("The action panel wins, then the stack, then an empty history, then no matches")
    func resolution() {
        #expect(state(actionPanel: true, stack: true) == .actionPanel)
        #expect(state(stack: true, historyEmpty: true) == .stack)
        #expect(state(historyEmpty: true, listIsEmpty: true) == .empty)
        #expect(state(historyEmpty: true, narrowed: true, listIsEmpty: true) == .noMatches)
        #expect(state(narrowed: true, listIsEmpty: true) == .noMatches)
        #expect(state(narrowed: true) == .list)
        // Rows still loading, or a search in flight, are not "no matches".
        #expect(state(listIsEmpty: true) == .list)
    }

    @Test(
        "Default list and no-matches drop permanent keyboard hints; first-run keeps settings/keys")
    func hintsPerState() {
        #expect(PanelFooterHint.hints(for: .list).isEmpty)
        #expect(PanelFooterHint.hints(for: .noMatches).isEmpty)
        #expect(PanelFooterHint.hints(for: .actionPanel) == [.pick, .run, .close])
        #expect(PanelFooterHint.hints(for: .stack) == [.addToStack])
        #expect(PanelFooterHint.hints(for: .empty) == [.settings, .keys])
    }

    @Test("Situational hints appear only when their condition applies")
    func conditionalHints() {
        #expect(
            PanelFooterHint.hints(for: .noMatches, hasAlternative: true, privateModeOff: true)
                == [.alternative, .privateModeOff])
        #expect(
            PanelFooterHint.hints(for: .list, offersEyedropper: true, privateModeOff: true)
                == [.eyedropper, .privateModeOff])
        #expect(
            PanelFooterHint.hints(for: .stack, offersEyedropper: true, privateModeOff: true)
                == [.privateModeOff, .addToStack])
        #expect(
            PanelFooterHint.hints(for: .stack, hasAlternative: true)
                == [.alternative, .addToStack])
        #expect(
            PanelFooterHint.hints(for: .empty, privateModeOff: true)
                == [.privateModeOff, .settings, .keys])
        #expect(
            PanelFooterHint.hints(
                for: .actionPanel, hasAlternative: true, offersEyedropper: true,
                privateModeOff: true) == [.pick, .run, .close])
    }

    @Test("Healthy capturing and quiet sync collapse the footer to zero height")
    func healthyFooterIsHidden() {
        let healthy = PanelFooterVisibility.resolve(
            chip: .capturing(frontApp: "Safari"),
            syncStatus: .upToDate(at: nil),
            hasPasteStackEntries: false,
            awaitsFirstCopy: false,
            hints: [])
        #expect(!healthy.isVisible)
        #expect(!healthy.showsCaptureChip)
        #expect(!healthy.showsSyncStatus)

        let smallBacklog = PanelFooterVisibility.resolve(
            chip: .capturing(frontApp: nil),
            syncStatus: .pending(PanelFooterVisibility.pendingSyncThreshold - 1),
            hasPasteStackEntries: false,
            awaitsFirstCopy: false,
            hints: [])
        #expect(!smallBacklog.isVisible)
    }

    @Test("Actionable capture, sync, stack, first-run, or situational hints show the footer")
    func actionableFooterStates() {
        let paused = PanelFooterVisibility.resolve(
            chip: .paused(.user), syncStatus: .idle,
            hasPasteStackEntries: false, awaitsFirstCopy: false, hints: [])
        #expect(paused.isVisible && paused.showsCaptureChip && !paused.showsSyncStatus)

        let privateMode = PanelFooterVisibility.resolve(
            chip: .privateMode(endsAt: nil), syncStatus: .idle,
            hasPasteStackEntries: false, awaitsFirstCopy: false, hints: [])
        #expect(privateMode.isVisible && privateMode.showsCaptureChip)

        let denied = PanelFooterVisibility.resolve(
            chip: .denied, syncStatus: .idle,
            hasPasteStackEntries: false, awaitsFirstCopy: false, hints: [])
        #expect(denied.isVisible && denied.showsCaptureChip)

        let syncFailed = PanelFooterVisibility.resolve(
            chip: .capturing(frontApp: nil), syncStatus: .failed(.offline),
            hasPasteStackEntries: false, awaitsFirstCopy: false, hints: [])
        #expect(syncFailed.isVisible && !syncFailed.showsCaptureChip && syncFailed.showsSyncStatus)

        let syncBacklog = PanelFooterVisibility.resolve(
            chip: .capturing(frontApp: nil),
            syncStatus: .pending(PanelFooterVisibility.pendingSyncThreshold),
            hasPasteStackEntries: false, awaitsFirstCopy: false, hints: [])
        #expect(syncBacklog.isVisible && syncBacklog.showsSyncStatus)

        let stack = PanelFooterVisibility.resolve(
            chip: .capturing(frontApp: nil), syncStatus: .idle,
            hasPasteStackEntries: true, awaitsFirstCopy: false, hints: [])
        #expect(stack.isVisible && stack.showsPasteStack && !stack.showsCaptureChip)

        let firstRun = PanelFooterVisibility.resolve(
            chip: .capturing(frontApp: nil), syncStatus: .idle,
            hasPasteStackEntries: false, awaitsFirstCopy: true, hints: [.settings, .keys])
        #expect(firstRun.isVisible && firstRun.showsCaptureChip && firstRun.showsHints)
    }
}
