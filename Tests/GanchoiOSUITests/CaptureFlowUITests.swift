import UIKit
import XCTest

/// iOS UI coverage for the capture→enrich path. XCTest lives ONLY in UI-test
/// targets; package unit tests are Swift Testing. These tests assert on the
/// iPhone capture screen and skip only on non-iPhone idioms, or when the
/// simulator pasteboard may be shared with a Mac someone is using. Every `-seed-*`, `-pin-*` and `-ui-test-*` launch argument these tests
/// pass is a DEBUG-only hook (the GanchoiOS scheme tests the Debug
/// configuration); a Release build ignores them.
final class CaptureFlowUITests: XCTestCase {
    /// Capture→saved via the deterministic seed path, independent of the system
    /// paste control exercised below: drives the SAME `IOSAppModel.ingest`
    /// capture→enrich path via `-seed-sample-clips` and asserts a seeded clip
    /// lands in the history list.
    @MainActor
    func testSeededCaptureAppearsInHistory() throws {
        try requirePhoneIdiom()
        let app = XCUIApplication()
        app.launchArguments = [
            "-skip-welcome-on-launch", "-force-ephemeral-store", "-seed-sample-clips"
        ]
        app.launch()
        defer { app.terminate() }

        let capture = app.descendants(matching: .any)["capture-screen"].firstMatch
        try capture.requireAppearance(
            within: 10, "capture screen must appear on iPhone")

        // The seeded clips flow through the real capture path (ingest → store
        // insert → search), so a `clip-row` must appear in the list. 15s, not
        // 8: on a cold shared-CI simulator the seed→ingest→refresh chain has
        // been observed to outlast the shorter wait while still succeeding.
        let rows = app.descendants(matching: .any).matching(identifier: "clip-row")
        XCTAssertTrue(
            rows.firstMatch.appears(within: 15),
            "a seeded clip must appear in the history via the capture path")
    }

    /// History rows share the Mac panel's row view; on iOS they must still
    /// grow with Dynamic Type rather than take the Mac's fixed sizes.
    @MainActor
    func testHistoryRowsFollowDynamicType() throws {
        let standard = try firstRowHeight(contentSize: "UICTContentSizeCategoryL")
        let larger = try firstRowHeight(contentSize: "UICTContentSizeCategoryXXXL")
        XCTAssertGreaterThan(
            larger, standard + 4, "a history row must grow with the system text size")
    }

    @MainActor
    private func firstRowHeight(contentSize: String) throws -> CGFloat {
        try requirePhoneIdiom()
        let app = XCUIApplication()
        app.launchArguments = [
            "-skip-welcome-on-launch", "-force-ephemeral-store", "-seed-sample-clips",
            "-UIPreferredContentSizeCategoryName", contentSize
        ]
        app.launch()
        defer { app.terminate() }
        let capture = app.descendants(matching: .any)["capture-screen"].firstMatch
        try capture.requireAppearance(
            within: 10, "capture screen must appear on iPhone")
        // Let the seed land before scrolling: rows arrive at the top of a lazy
        // list, and larger text can push them below the status area.
        let row = app.descendants(matching: .any).matching(identifier: "clip-row").firstMatch
        if !row.appears(within: 15) {
            for _ in 0..<4 where !row.exists { capture.swipeUp() }
        }
        XCTAssertTrue(row.appears(within: 3), "a seeded clip must be listed")
        return row.frame.height
    }

    /// Chooses a palette token through the iPhone UI and reopens the editor to
    /// prove the value survived the durable store write and model refresh.
    @MainActor
    func testBoardAppearancePersistsPaletteSelection() throws {
        try requirePhoneIdiom()
        let app = XCUIApplication()
        app.launchArguments = [
            "-skip-welcome-on-launch", "-use-temp-durable-store", "-seed-sample-boards",
            "-force-free-tier",
            "-AppleLanguages", "(en)"
        ]
        app.launch()
        defer { app.terminate() }

        let capture = app.descendants(matching: .any)["capture-screen"].firstMatch
        try capture.requireAppearance(
            within: 10, "capture screen must appear on iPhone")
        let board = app.buttons.matching(
            NSPredicate(
                format: "label == %@ OR label BEGINSWITH %@", "Seed board 1", "Seed board 1,")
        ).firstMatch
        try board.requireHittable(
            within: 8, "seeded board chip must be reachable on iPhone")

        try openAppearanceEditor(for: board, in: app)
        let blue = app.buttons["board-color-2E70D1"].firstMatch
        try blue.requireHittable(
            within: 4, "board color controls must be reachable on iPhone")
        blue.tap()
        XCTAssertTrue(waitForSelected(blue), "tapping a swatch must select it")

        let save = app.buttons["board-appearance-save"].firstMatch
        XCTAssertTrue(save.appears(within: 2))
        save.tap()
        // Use XCTest's element wait so disappearance is checked against fresh
        // accessibility snapshots, not an async generic predicate scheduler.
        XCTAssertTrue(
            save.waitForNonexistence(timeout: 5),
            "a successful durable update must dismiss the editor")

        try openAppearanceEditor(for: board, in: app)
        let persisted = app.buttons["board-color-2E70D1"].firstMatch
        XCTAssertTrue(persisted.appears(within: 4))
        XCTAssertTrue(
            waitForSelected(persisted),
            "reopening after model refresh must retain the persisted palette token")
    }

    /// Predicate expectations sample about once a second, so the timeout
    /// must span several samples.
    @MainActor
    private func waitForSelected(_ element: XCUIElement) -> Bool {
        let selected = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "Selected"), object: element)
        return XCTWaiter.wait(for: [selected], timeout: 4) == .completed
    }

    @MainActor
    private func openAppearanceEditor(
        for board: XCUIElement, in app: XCUIApplication
    ) throws {
        board.press(forDuration: 1)
        let customize = app.buttons["Customize board…"].firstMatch
        try customize.requireHittable(
            within: 4, "board appearance context action must be reachable on iPhone")
        customize.tap()
        XCTAssertTrue(
            app.buttons["board-color-automatic"].firstMatch.appears(within: 4),
            "the board appearance action must open its editor")
    }

    /// Drives the `UIPasteControl` tap end to end. The control grants one-shot
    /// pasteboard access on tap with NO permission prompt, so a synthetic tap
    /// exercises the real handoff: seed the system pasteboard, tap the control
    /// in the bottom bar, and `ingest` shows the `save-note` ("Saved")
    /// confirmation, saves the text as a history row, and dismisses the note.
    ///
    /// The test only ever touches a pasteboard it owns. The simulator mirrors this
    /// pasteboard to the Mac's clipboard, even with Simulator.app closed, so the
    /// sample is written only where the hosted workflows say the Mac is
    /// disposable (`GANCHO_DISPOSABLE_PASTEBOARD`). Reading content it did not
    /// write asks iOS for paste permission (a prompt once stalled this test for
    /// 26 minutes). So occupancy is checked through metadata alone, the sample
    /// goes only onto an empty pasteboard, and teardown clears it only while the
    /// sample is still the latest write.
    ///
    /// The note normally lives two seconds. On the hosted runner the paste
    /// landed (the history row and the durable "Saved" chip were in the
    /// failure hierarchy) but the note had come and gone between two
    /// accessibility snapshots, which can be seconds apart there. The app is
    /// therefore launched with a longer note lifetime, the test proves the
    /// note is the tap's own (none is on screen before it), asserts the
    /// durable outcome (the pasted text as a history row), and then asserts
    /// the dismissal, so the product's own timer stays covered.
    @MainActor
    func testPasteControlTapSavesPasteboardContent() throws {
        try requirePhoneIdiom()
        let sample = "gancho paste-drive sample"
        let noteLifetime = 15
        let pasteboard = UIPasteboard.general
        // Metadata only: none of these reads the content or prompts.
        let occupied =
            pasteboard.hasStrings || pasteboard.hasURLs || pasteboard.hasImages
            || pasteboard.hasColors
        var sampleChangeCount: Int?
        if hasDisposablePasteboard, !occupied {
            pasteboard.string = sample
            sampleChangeCount = pasteboard.changeCount
        }
        defer {
            // A copy made after the sample, on the Mac or in the simulator, is
            // someone else's: leave it.
            if let sampleChangeCount, pasteboard.changeCount == sampleChangeCount {
                pasteboard.items = []
            }
        }

        let app = XCUIApplication()
        app.launchArguments = [
            "-skip-welcome-on-launch", "-force-ephemeral-store", "-AppleLanguages", "(en)",
            "-ui-test-save-note-lifetime", "\(noteLifetime)",
            "-ui-test-saved-open-window", "120"
        ]
        app.launch()
        defer { app.terminate() }

        let capture = app.descendants(matching: .any)["capture-screen"].firstMatch
        try capture.requireAppearance(
            within: 10, "capture screen must appear on iPhone")
        // The control's identity and label are the app's, whatever the
        // pasteboard holds, so they are asserted before any skip.
        let paste = app.descendants(matching: .any)["paste-control"].firstMatch
        guard paste.appears(within: 5) else {
            XCTFail("paste control not found on the capture screen (see PasteControlView)")
            return
        }
        // SwiftUI writes its accessibility attributes onto the hosted control;
        // the wrapper's own VoiceOver label must survive that bridging.
        XCTAssertEqual(paste.label, "Paste into Gancho")

        try XCTSkipUnless(
            hasDisposablePasteboard,
            "writing the simulator pasteboard also replaces this Mac's clipboard; on a "
                + "disposable Mac set TEST_RUNNER_GANCHO_DISPOSABLE_PASTEBOARD=1.")
        guard sampleChangeCount != nil else {
            throw XCTSkip(
                "the simulator pasteboard already holds content this test did not write; "
                    + "the paste handoff runs only on an empty pasteboard so a synced clipboard "
                    + "is never replaced. Run it on a fresh simulator.")
        }
        // Causation: the note asserted below must be THIS tap's. A leftover
        // shared-inbox item ingested at activation would already show one.
        let note = app.descendants(matching: .any)["save-note"].firstMatch
        XCTAssertFalse(note.exists, "no status note may be on screen before the tap")
        // iOS 27 gives the system paste control no activation point; tap its center.
        paste.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()

        // The handoff runs `IOSAppModel.ingest(providers:)`: the status row
        // shows the `save-note` ("Saved") chip, a success-kind note, and the
        // pasted text lands in history as a row. The waits are bounded
        // generously: the hosted runner is slow, and existence polling samples
        // about once per second — which is also why the note lifetime above
        // is far longer than the two seconds a user sees.
        XCTAssertTrue(note.appears(within: 15), "the Saved note must show")
        XCTAssertTrue(note.label.contains("Saved"), "the note was \(note.label)")
        XCTAssertEqual(note.value as? String, "Done", "a saved note must expose its success kind")
        let row = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'clip-row' AND label CONTAINS %@", sample)
        ).firstMatch
        XCTAssertTrue(
            row.appears(within: 15),
            "tapping the paste control must save the pasteboard content as a history row")
        // The product's own dismissal, at the lifetime the launch asked for.
        XCTAssertTrue(
            note.waitForNonexistence(timeout: Double(noteLifetime) + 15),
            "the note must dismiss after its lifetime")

        assertOpenShowsTheSave(in: app)
    }

    private var hasDisposablePasteboard: Bool {
        ProcessInfo.processInfo.environment["GANCHO_DISPOSABLE_PASTEBOARD"] == "1"
    }

    /// The card offers the fresh save; Open shows that clip's detail.
    @MainActor
    private func assertOpenShowsTheSave(in app: XCUIApplication) {
        let open = app.buttons["pasteboard-saved-open"].firstMatch
        XCTAssertTrue(open.appears(within: 5), "the card must offer to open the save")
        open.tap()
        let detail = app.descendants(matching: .any).matching(
            NSPredicate(
                format: "identifier IN %@",
                ["detail-title", "detail-edit-title", "detail-add-to-board"])
        ).firstMatch
        XCTAssertTrue(detail.appears(within: 10), "Open must show the saved clip")
    }

    /// Spanish at the largest accessibility text size once squeezed the sensed
    /// type to nothing and pushed the info button off screen. The status row
    /// must reflow instead: the type keeps a readable width and the button
    /// stays a reachable 44 pt target inside the screen.
    @MainActor
    func testPasteboardStatusRowReflowsAtAccessibilitySizes() throws {
        try assertStatusRowReflows(pinningLongNote: false)
    }

    /// The same at the largest accessibility size with a long real status note
    /// in the chip, the widest thing the row ever shows.
    @MainActor
    func testLongStatusNoteReflowsAtAccessibilitySizes() throws {
        try assertStatusRowReflows(pinningLongNote: true)
    }

    @MainActor
    private func assertStatusRowReflows(pinningLongNote: Bool) throws {
        try requirePhoneIdiom()
        let app = XCUIApplication()
        // The durable throwaway store keeps the "history isn't being saved"
        // banner away, which at this size would fill the screen on its own.
        app.launchArguments =
            [
                "-skip-welcome-on-launch", "-use-temp-durable-store", "-force-free-tier",
                "-AppleLanguages", "(es)", "-AppleLocale", "es_ES",
                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"
            ] + (pinningLongNote ? ["-pin-long-save-note"] : [])
        app.launch()
        defer { app.terminate() }

        let capture = app.descendants(matching: .any)["capture-screen"].firstMatch
        try capture.requireAppearance(
            within: 10, "capture screen must appear on iPhone")
        let info = app.buttons["pasteboard-info"].firstMatch
        guard info.appears(within: 5) else {
            XCTFail("the clipboard privacy info button must be on the capture screen")
            return
        }
        let screen = app.frame
        XCTAssertTrue(info.isHittable, "the privacy explanation must stay reachable")
        XCTAssertGreaterThanOrEqual(info.frame.width, 44, "the info target must stay operable")
        XCTAssertGreaterThanOrEqual(info.frame.height, 44, "the info target must stay operable")
        XCTAssertTrue(screen.contains(info.frame), "the info button must stay inside the screen")

        let title = app.staticTexts["pasteboard-status-title"].firstMatch
        XCTAssertTrue(title.exists, "the sensed type must be on the status row")
        XCTAssertGreaterThan(title.frame.width, 44, "the sensed type must keep a readable width")
        XCTAssertTrue(screen.contains(title.frame), "the sensed type must stay inside the screen")

        if pinningLongNote {
            let note = app.descendants(matching: .any)["save-note"].firstMatch
            XCTAssertTrue(note.appears(within: 3), "the pinned note must show")
            XCTAssertTrue(screen.contains(note.frame), "a long note must wrap, not run off screen")
            // The pinned load failure must not read as a success: its kind is
            // the chip's accessibility value ("Error" in Spanish too).
            XCTAssertEqual(
                note.value as? String, "Error", "a failure note must expose its kind")
        }
    }
}
