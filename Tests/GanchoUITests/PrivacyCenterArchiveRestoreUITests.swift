import XCTest

/// The archived-history cards offer merge, replace, undo, and cleanup for each recovery state.
final class PrivacyCenterArchiveRestoreUITests: XCTestCase {
    @MainActor
    private func launch(
        state: String, language: String = "en", appearance: String = "light"
    ) -> GanchoUITestApplication {
        let app = GanchoUITestApplication()
        app.launchArguments = [
            "-regular-activation-for-ui-tests",
            "-use-temp-durable-store", "-open-privacy-center-on-launch", "-start-capture-paused",
            "-has-seen-welcome", "YES",
            "-ui-test-defaults-suite", "com.johnny4young.gancho.uitests.\(UUID().uuidString)",
            "-AppleLanguages", "(\(language))", "-appearance", appearance,
            "-ui-test-archive-restore", state, "-hold-toasts-for-ui-test"
        ]
        app.launch()
        app.activate()
        return app
    }

    @MainActor
    func testInterruptedRestoreOffersUndo() throws {
        let app = launch(state: "interrupted")
        defer { app.terminate() }
        let undo = app.buttons["privacy-restore-undo"].firstMatch
        XCTAssertTrue(undo.appears(within: 10))
        XCTAssertEqual(undo.label, "Undo restore")
        XCTAssertEqual(
            app.buttons["privacy-relaunch-archive-restore"].firstMatch.label, "Relaunch")
    }

    @MainActor
    func testScheduledRestoreOffersCancel() throws {
        let app = launch(state: "scheduled")
        defer { app.terminate() }
        let cancel = app.buttons["privacy-restore-cancel"].firstMatch
        XCTAssertTrue(cancel.appears(within: 10))
        XCTAssertEqual(cancel.label, "Cancel restore")
        XCTAssertTrue(app.buttons["privacy-relaunch-archive-restore"].firstMatch.exists)
        XCTAssertFalse(app.buttons["privacy-restore-undo"].firstMatch.exists)
        XCTAssertFalse(app.buttons["privacy-delete-archived-copies"].firstMatch.exists)
    }

    @MainActor
    func testArchivedCopiesDeleteAfterConfirmation() throws {
        let app = launch(state: "copies")
        defer { app.terminate() }
        let delete = app.buttons["privacy-delete-archived-copies"].firstMatch
        XCTAssertTrue(delete.appears(within: 10))
        XCTAssertEqual(delete.label, "Delete archived copies…")

        let card = app.descendants(matching: .any)["privacy-archived-copies-card"].firstMatch
        XCTAssertTrue(card.appears(within: 5))
        let hasExpiry = card.staticTexts.allElementsBoundByIndex.contains {
            (($0.value as? String) ?? $0.label).contains("Next automatic removal on")
        }
        XCTAssertTrue(
            hasExpiry, "Superseded archived copies card should display its auto-expiry date")

        app.activate()
        try SynthesizedInput.requireForeground(app)
        delete.click()
        let confirmation = app.windows["Privacy Center"].sheets.firstMatch
        XCTAssertTrue(confirmation.appears(within: 3))
        confirmation.buttons["Cancel"].click()
        XCTAssertTrue(confirmation.waitForNonexistence(timeout: 3))
        XCTAssertTrue(delete.exists)

        delete.click()
        XCTAssertTrue(confirmation.appears(within: 3))
        confirmation.buttons["Delete"].click()
        XCTAssertTrue(card.waitForNonexistence(timeout: 5))
    }

    @MainActor
    func testRecoverableCardShowsMergePrimaryAndReplaceConfirmationCounts() throws {
        let app = launch(state: "recoverable")
        defer { app.terminate() }

        let merge = app.buttons["privacy-merge-archive-button"].firstMatch
        XCTAssertTrue(merge.appears(within: 10))
        XCTAssertEqual(merge.label, "Merge clips")

        // Some clips may already be here, so the card promises nothing about them.
        let card = app.descendants(matching: .any)["privacy-archive-recovery-card"].firstMatch
        XCTAssertTrue(texts(in: card).contains("18 clips set aside on"))
        XCTAssertFalse(texts(in: card).contains("merged"), texts(in: card))

        let replace = app.buttons["privacy-restore-archive-button"].firstMatch
        XCTAssertTrue(replace.exists)
        XCTAssertEqual(replace.label, "Replace history…")
        XCTAssertEqual(app.buttons["privacy-delete-archive-button"].firstMatch.label, "Delete…")

        app.activate()
        try SynthesizedInput.requireForeground(app)
        replace.click()

        let alert = app.windows["Privacy Center"].sheets.firstMatch
        XCTAssertTrue(alert.appears(within: 3))
        let alertTexts = texts(in: alert)
        XCTAssertTrue(
            alertTexts.contains("43") && alertTexts.contains("18"),
            "Replace confirmation must show both current (43, read again) and archived (18) counts, got: \(alertTexts)"
        )
        XCTAssertTrue(alert.buttons["Replace and Relaunch"].exists)
        alert.buttons["Cancel"].click()
        XCTAssertTrue(alert.waitForNonexistence(timeout: 3))
    }

    /// The toast says what the merge did, and when the archive still holds more.
    @MainActor
    func testMergeSaysWhatItDid() throws {
        let messages = [
            "en": [
                "nothing": "Nothing new to merge.", "updated": "Updated your current history.",
                "added": "Merged 3 clips."
            ],
            "es": [
                "nothing": "No hay nada nuevo que combinar.",
                "updated": "Se actualizó tu historial actual.",
                "added": "Se combinaron 3 clips."
            ]
        ]
        let details = [
            "en": "Some archived content wasn’t added.",
            "es": "Parte del contenido archivado no se agregó."
        ]
        for (language, outcomes) in messages {
            let detail = try XCTUnwrap(details[language])
            for (outcome, message) in outcomes {
                for isPartial in [false, true] {
                    let app = launch(
                        state: "recoverable,\(outcome)" + (isPartial ? ",partial" : ""),
                        language: language, appearance: isPartial ? "dark" : "light")
                    defer { app.terminate() }
                    let merge = app.buttons["privacy-merge-archive-button"].firstMatch
                    XCTAssertTrue(merge.appears(within: 10))
                    try SynthesizedInput.requireForeground(app)
                    merge.click()
                    XCTAssertTrue(app.staticTexts[message].firstMatch.appears(within: 5), message)
                    XCTAssertEqual(app.staticTexts[detail].firstMatch.exists, isPartial)
                    XCTAssertTrue(merge.exists)
                    try keepRender(
                        of: "gancho-toast-panel", in: app,
                        named: "\(outcome)-\(isPartial ? "partial" : "complete")-\(language)")
                }
            }
        }
    }

    @MainActor
    func testEveryArchiveHasACardAndIsDeletedAlone() throws {
        let app = launch(state: "recoverable,older")
        defer { app.terminate() }
        let deletes = app.buttons.matching(identifier: "privacy-delete-archive-button")
        XCTAssertTrue(deletes.firstMatch.appears(within: 10))
        XCTAssertEqual(deletes.count, 2)
        XCTAssertEqual(
            app.buttons.matching(identifier: "privacy-merge-archive-button").count, 2)
        let details = app.windows["Privacy Center"].staticTexts
        func archive(of count: Int) -> XCUIElement {
            details.matching(
                NSPredicate(
                    format: "label BEGINSWITH %@ OR value BEGINSWITH %@",
                    "\(count) clips set aside on", "\(count) clips set aside on")
            ).firstMatch
        }
        XCTAssertTrue(archive(of: 18).exists)
        XCTAssertTrue(archive(of: 7).exists)

        app.activate()
        try SynthesizedInput.requireForeground(app)
        deletes.element(boundBy: 0).click()
        let alert = app.windows["Privacy Center"].sheets.firstMatch
        XCTAssertTrue(alert.appears(within: 3))
        alert.buttons["Cancel"].click()
        XCTAssertTrue(alert.waitForNonexistence(timeout: 3))
        XCTAssertEqual(deletes.count, 2)

        deletes.element(boundBy: 0).click()
        XCTAssertTrue(alert.appears(within: 3))
        alert.buttons["Delete"].click()
        XCTAssertTrue(archive(of: 18).waitForNonexistence(timeout: 5))
        XCTAssertTrue(archive(of: 7).exists)
        XCTAssertEqual(deletes.count, 1)
    }

    /// Five archives, the undo and the copies are taller than the window.
    @MainActor
    func testLastOfSeveralArchivesIsReachable() throws {
        let app = launch(state: "recoverable,many,replaced")
        defer { app.terminate() }
        let window = app.windows["Privacy Center"]
        XCTAssertTrue(
            app.buttons["privacy-delete-archive-button"].firstMatch.appears(within: 10))
        app.activate()
        try SynthesizedInput.requireForeground(app)
        try keepRender(of: "Privacy Center", in: app, named: "several-archives-top")

        let form = window.scrollViews.firstMatch
        let copies = app.buttons["privacy-delete-archived-copies"].firstMatch
        XCTAssertTrue(copies.revealByScrolling(in: form))
        XCTAssertTrue(window.frame.contains(copies.frame))
        try keepRender(of: "Privacy Center", in: app, named: "several-archives-scrolled")

        let deletes = app.buttons.matching(identifier: "privacy-delete-archive-button")
        let last = deletes.element(boundBy: deletes.count - 1)
        XCTAssertTrue(last.revealByScrolling(in: form))
        XCTAssertTrue(window.frame.contains(last.frame))
        last.click()
        let alert = window.sheets.firstMatch
        XCTAssertTrue(alert.appears(within: 3))
        XCTAssertTrue(texts(in: alert).contains("4 clips"), texts(in: alert))
        alert.buttons["Cancel"].click()
        XCTAssertTrue(alert.waitForNonexistence(timeout: 3))
    }

    @MainActor
    func testUnreadableHistoryOffersNoMergeAndClaimsNoCount() throws {
        let app = launch(state: "recoverable,replaced,unopened")
        defer { app.terminate() }
        let replace = app.buttons["privacy-restore-archive-button"].firstMatch
        XCTAssertTrue(replace.appears(within: 10))
        XCTAssertFalse(app.buttons["privacy-merge-archive-button"].firstMatch.exists)
        let undoCard = app.descendants(matching: .any)["privacy-archive-undo-card"].firstMatch
        XCTAssertTrue(texts(in: undoCard).contains("Restore 25 replaced clips."))

        app.activate()
        try SynthesizedInput.requireForeground(app)
        replace.click()
        let alert = app.windows["Privacy Center"].sheets.firstMatch
        XCTAssertTrue(alert.appears(within: 3))
        XCTAssertTrue(
            texts(in: alert).contains(
                "Your current history can’t be read. Gancho sets it aside and replaces it with 18 archived clips."
            ), texts(in: alert))
        alert.buttons["Cancel"].click()
        XCTAssertTrue(alert.waitForNonexistence(timeout: 3))
    }

    @MainActor
    private func texts(in element: XCUIElement) -> String {
        element.staticTexts.allElementsBoundByIndex.map {
            (($0.value as? String).flatMap { $0.isEmpty ? nil : $0 }) ?? $0.label
        }.joined(separator: " ")
    }

    @MainActor
    func testArchiveCardButtonsFit() throws {
        for (language, appearance) in [("en", "light"), ("en", "dark"), ("es", "light")] {
            let app = launch(state: "recoverable,older", language: language, appearance: appearance)
            defer { app.terminate() }
            let card = app.descendants(matching: .any)["privacy-archive-recovery-card"].firstMatch
            XCTAssertTrue(card.appears(within: 10))
            let buttons = ["delete", "restore", "merge"].map {
                app.buttons["privacy-\($0)-archive-button"].firstMatch.frame
            }
            for frame in buttons {
                XCTAssertTrue(card.frame.contains(frame), "\(language): \(frame) in \(card.frame)")
            }
            for (left, right) in zip(buttons, buttons.dropFirst()) {
                XCTAssertLessThanOrEqual(left.maxX, right.minX, language)
            }
            try keepRender(
                of: language == "es" ? "Centro de Privacidad" : "Privacy Center", in: app,
                named: "archive-cards-\(language)-\(appearance)")
        }
    }

    @MainActor
    func testUndoCardRendersIndependentlyWithExpiryAlongsideRecoverableCard() throws {
        let app = launch(state: "recoverable,replaced")
        defer { app.terminate() }

        let recoveryCard = app.descendants(matching: .any)["privacy-archive-recovery-card"]
            .firstMatch
        let undoCard = app.descendants(matching: .any)["privacy-archive-undo-card"].firstMatch
        let undoButton = app.buttons["privacy-undo-last-restore-button"].firstMatch
        XCTAssertTrue(recoveryCard.appears(within: 10))
        XCTAssertTrue(undoCard.appears(within: 5))
        XCTAssertTrue(undoButton.exists)
        XCTAssertEqual(undoButton.label, "Undo last restore…")

        let undoCardTexts = texts(in: undoCard)
        XCTAssertTrue(
            undoCardTexts.contains("25") && undoCardTexts.contains("42")
                && undoCardTexts.contains("Kept until"),
            "Undo card must display replaced count, current count, and expiry date, got: \(undoCardTexts)"
        )

        app.activate()
        try SynthesizedInput.requireForeground(app)
        undoButton.click()
        let alert = app.windows["Privacy Center"].sheets.firstMatch
        XCTAssertTrue(alert.appears(within: 3))
        let alertTexts = texts(in: alert)
        XCTAssertTrue(
            alertTexts.contains("25") && alertTexts.contains("43"),
            "Undo alert must show both previous (25) and current (43, read again) counts, got: \(alertTexts)"
        )
        XCTAssertTrue(alert.buttons["Undo and Relaunch"].exists)
        alert.buttons["Cancel"].click()
        XCTAssertTrue(alert.waitForNonexistence(timeout: 3))
    }
}
