import XCTest

@MainActor
final class OfflineFlowUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testLocalMemoryRequiresOptInAndRevocationPersists() {
        let app = XCUIApplication()
        app.launch()

        let memory = app.buttons["localMemory"].firstMatch
        scrollTo(memory, in: app, upwards: true)
        memory.tap()
        app.buttons["New local conversation"].tap()
        XCTAssertTrue(app.staticTexts["Local memory is off."].exists)
        XCTAssertFalse(app.textFields["preferenceValue"].exists)
        app.buttons["Enable local memory"].tap()

        let value = app.textFields["preferenceValue"]
        scrollTo(value, in: app, upwards: true)
        value.tap()
        value.typeText("SYNTHETIC brief replies")
        let evidence = app.textFields["preferenceEvidence"]
        evidence.tap()
        evidence.typeText("SYNTHETIC manual choice")
        let save = app.buttons["Save preference"]
        scrollTo(save, in: app, upwards: true)
        save.tap()
        let saved = app.staticTexts["SYNTHETIC brief replies"]
        scrollTo(saved, in: app, upwards: true)
        XCTAssertTrue(saved.exists)

        app.terminate()
        app.launch()
        scrollTo(memory, in: app, upwards: true)
        memory.tap()
        scrollTo(saved, in: app, upwards: true)
        XCTAssertTrue(saved.exists)
        let savedEvidence = app.staticTexts["SYNTHETIC manual choice"]
        scrollTo(savedEvidence, in: app, upwards: true)
        XCTAssertTrue(savedEvidence.exists)

        let revoke = app.buttons["Turn off and delete memory"]
        scrollTo(revoke, in: app, upwards: false)
        revoke.tap()
        XCTAssertTrue(app.staticTexts["Local memory is off."].exists)
        XCTAssertFalse(saved.exists)
    }

    func testLocalSessionKeepsUnconfirmedRepeatedLines() {
        let app = XCUIApplication()
        app.launch()
        let session = app.buttons["localSession"].firstMatch
        scrollTo(session, in: app, upwards: true)
        session.tap()
        app.buttons["Start local session"].tap()

        let input = app.descendants(matching: .any)["sessionInput"].firstMatch
        let add = app.buttons["Add separate segment"]
        for _ in 0..<2 {
            input.tap()
            input.typeText("SYNTHETIC repeated line")
            add.tap()
        }
        XCTAssertTrue(app.staticTexts["sessionSegment0"].exists)
        XCTAssertTrue(app.staticTexts["sessionSegment1"].exists)

        app.buttons["Stop and discard session"].tap()
        XCTAssertTrue(app.buttons["Start local session"].exists)
        XCTAssertFalse(app.staticTexts["sessionSegment0"].exists)
        XCTAssertFalse(app.staticTexts["sessionSegment1"].exists)
    }

    func testLocalMemoryResetRequiresConfirmationAndErasesTheStore() {
        let app = XCUIApplication()
        app.launch()

        let memory = app.buttons["localMemory"].firstMatch
        scrollTo(memory, in: app, upwards: true)
        memory.tap()
        app.buttons["New local conversation"].tap()
        let selectedID = app.staticTexts.containing(NSPredicate(format: "label MATCHES %@", "[0-9A-F-]{36}")).firstMatch
        XCTAssertTrue(selectedID.exists)
        let originalID = selectedID.label
        app.buttons["Enable local memory"].tap()

        let value = app.textFields["preferenceValue"]
        scrollTo(value, in: app, upwards: true)
        value.tap()
        value.typeText("SYNTHETIC reset preference")
        let evidence = app.textFields["preferenceEvidence"]
        evidence.tap()
        evidence.typeText("SYNTHETIC reset evidence")
        let save = app.buttons["Save preference"]
        scrollTo(save, in: app, upwards: true)
        save.tap()
        let saved = app.staticTexts["SYNTHETIC reset preference"]
        scrollTo(saved, in: app, upwards: true)

        let reset = app.buttons["resetLocalMemory"]
        scrollTo(reset, in: app, upwards: true)
        reset.tap()
        let confirmation = app.alerts["Delete all local memory?"]
        XCTAssertTrue(confirmation.exists)
        confirmation.buttons["Cancel"].tap()
        XCTAssertTrue(saved.exists)

        reset.tap()
        confirmation.buttons["Delete all memory"].tap()
        XCTAssertFalse(selectedID.exists)
        XCTAssertFalse(value.exists)
        XCTAssertFalse(saved.exists)

        scrollTo(reset, in: app, upwards: true)
        reset.tap()
        confirmation.buttons["Delete all memory"].tap()
        XCTAssertFalse(app.staticTexts["Local memory reset did not finish. Try again."].exists)

        let requested = app.textFields["Existing conversation ID"]
        scrollTo(requested, in: app, upwards: false)
        requested.tap()
        requested.typeText(originalID)
        app.buttons["Open local conversation"].tap()
        XCTAssertTrue(app.staticTexts["Local memory is off."].exists)
        app.buttons["Enable local memory"].tap()
        scrollTo(value, in: app, upwards: true)
        XCTAssertFalse(saved.exists)
        XCTAssertFalse(app.staticTexts["SYNTHETIC reset evidence"].exists)
    }

    func testOutcomeReviewLeavesUnverifiedSendUnknown() {
        let app = XCUIApplication()
        app.launch()

        let memory = app.buttons["localMemory"].firstMatch
        scrollTo(memory, in: app, upwards: true)
        memory.tap()
        app.buttons["New local conversation"].tap()
        app.navigationBars.buttons.firstMatch.tap()

        let session = app.buttons["localSession"].firstMatch
        scrollTo(session, in: app, upwards: true)
        session.tap()
        let start = app.buttons["Start session for selected conversation"]
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        start.tap()
        let input = app.descendants(matching: .any)["sessionInput"].firstMatch
        input.tap()
        input.typeText("SYNTHETIC selected line")
        app.buttons["Add separate segment"].tap()

        let review = app.buttons["Review outcome"]
        scrollTo(review, in: app, upwards: true)
        review.tap()
        let goal = app.textFields["Original goal"]
        XCTAssertTrue(goal.waitForExistence(timeout: 5))
        goal.tap()
        goal.typeText("SYNTHETIC confirm practice time")

        let evaluate = app.buttons["Review this exchange"]
        scrollTo(evaluate, in: app, upwards: true)
        evaluate.tap()
        let unknown = app.staticTexts["Outcome unknown. A matching sent line and later reply are required."]
        scrollTo(unknown, in: app, upwards: true)
        XCTAssertTrue(unknown.exists)
        XCTAssertFalse(app.buttons["Goal achieved"].exists)
    }

    func testOfflineReplyRequiresExplicitCopyAndRevocationStopsAssistance() {
        let app = XCUIApplication()
        app.launch()

        stageContext(in: app)

        let reply = app.buttons["Reply"]
        scrollTo(reply, in: app, upwards: true)
        XCTAssertTrue(reply.isEnabled)
        reply.tap()
        let copy = app.buttons["Copy suggestion"]
        scrollTo(copy, in: app, upwards: true)
        XCTAssertTrue(app.staticTexts["Acknowledge first"].exists)
        XCTAssertTrue(app.staticTexts["Keeps the reply brief. Details can wait for a follow-up."].exists)
        copy.tap()
        let alternate = app.buttons["Copy alternative"]
        scrollTo(alternate, in: app, upwards: true)
        XCTAssertTrue(app.staticTexts["Clarify next steps"].exists)
        XCTAssertTrue(app.staticTexts["Clarifies expectations and adds another turn."].exists)
        XCTAssertTrue(alternate.isEnabled)
        let timing = app.staticTexts["localReplyDuration"]
        scrollTo(timing, in: app, upwards: true)
        XCTAssertTrue(timing.label.hasPrefix("Local reply "))

        let host = XCUIApplication(bundleIdentifier: "local.communication.synthetic-host")
        host.launch()
        let composer = host.textFields["syntheticComposer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "Synthetic composer")
        composer.tap()
        composer.press(forDuration: 1)
        let paste = host.menuItems["Paste"].firstMatch
        if paste.waitForExistence(timeout: 2) {
            paste.tap()
        } else {
            host.buttons["Paste"].firstMatch.tap()
        }
        let allowPaste = host.buttons["Allow Paste"].firstMatch
        if allowPaste.waitForExistence(timeout: 2) {
            allowPaste.tap()
        }
        XCTAssertEqual(composer.value as? String, "Let me check and get back to you.")

        app.activate()
        let revoke = app.buttons["Revoke staged context"]
        scrollTo(revoke, in: app, upwards: false)
        revoke.tap()
        XCTAssertTrue(app.staticTexts["Staged context revoked."].exists)

        scrollTo(reply, in: app, upwards: true)
        XCTAssertFalse(reply.isEnabled)
        XCTAssertFalse(copy.exists)
    }

    func testThirdPartyKeyboardPreviewsButOnlyTypesUserKeys() {
        let app = XCUIApplication()
        app.launch()
        stageContext(in: app)

        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.launch()
        for label in ["General", "Keyboard"] {
            let row = settings.staticTexts[label].firstMatch
            scrollTo(row, in: settings, upwards: true)
            row.tap()
        }
        settings.buttons["KEYBOARDS"].firstMatch.tap()
        let installed = settings.staticTexts["Communication Spike"].firstMatch
        if !installed.exists {
            settings.descendants(matching: .any)
                .matching(NSPredicate(format: "label BEGINSWITH %@", "Add New Keyboard"))
                .firstMatch.tap()
            let keyboard = settings.staticTexts["Communication Spike"].firstMatch
            scrollTo(keyboard, in: settings, upwards: true)
            keyboard.tap()
            XCTAssertTrue(installed.waitForExistence(timeout: 5))
        }

        let host = XCUIApplication(bundleIdentifier: "local.communication.synthetic-host")
        host.launch()
        let composer = host.textFields["syntheticComposer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap()
        let reply = host.buttons["Reply"]
        if !reply.exists {
            let globe = host.buttons.matching(NSPredicate(format: "label IN %@", ["Next keyboard", "Switch Keyboard", "Switch keyboard"])).firstMatch
            XCTAssertTrue(globe.waitForExistence(timeout: 5))
            globe.press(forDuration: 1)
            host.descendants(matching: .any)["Communication Spike"].firstMatch.tap()
        }

        XCTAssertTrue(reply.waitForExistence(timeout: 5))
        XCTAssertTrue(reply.isEnabled)
        reply.tap()
        let preview = host.staticTexts.containing(
            NSPredicate(format: "label CONTAINS %@", "Let me check and get back to you.")
        ).firstMatch
        XCTAssertTrue(preview.exists)
        XCTAssertEqual(composer.value as? String, "Synthetic composer")
        let cancel = host.buttons["Cancel"]
        cancel.tap()
        XCTAssertFalse(cancel.exists)
        XCTAssertFalse(preview.exists)
        XCTAssertEqual(composer.value as? String, "Synthetic composer")

        app.activate()
        let revoke = app.buttons["Revoke staged context"]
        scrollTo(revoke, in: app, upwards: false)
        revoke.tap()
        XCTAssertTrue(app.staticTexts["Staged context revoked."].exists)

        host.activate()
        composer.tap()
        XCTAssertTrue(reply.waitForExistence(timeout: 5))
        XCTAssertFalse(reply.isEnabled)
        host.buttons["q"].tap()
        XCTAssertEqual(composer.value as? String, "q")
    }

    private func stageContext(in app: XCUIApplication) {
        let input = app.textViews["Context to stage"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        input.typeText("SYNTHETIC: 3 PM?")
        app.buttons["Stage context"].tap()
        XCTAssertTrue(app.staticTexts["Staged for up to five minutes."].exists)
    }

    private func scrollTo(_ element: XCUIElement, in app: XCUIApplication, upwards: Bool) {
        for _ in 0..<5 {
            if element.isHittable { return }
            if upwards {
                app.swipeUp()
            } else {
                app.swipeDown()
            }
        }
        XCTAssertTrue(element.isHittable)
    }
}
