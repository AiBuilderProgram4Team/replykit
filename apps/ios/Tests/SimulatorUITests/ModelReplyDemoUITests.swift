import XCTest

@MainActor
final class ModelReplyDemoUITests: XCTestCase {
    func testDisplaysBoundPracticeReply() throws {
        let app = XCUIApplication()
        for setting in ["COMM_MODEL_DEMO_TOKEN", "COMM_MODEL_DEMO_PORT"] {
            app.launchEnvironment[setting] = try XCTUnwrap(ProcessInfo.processInfo.environment[setting])
        }
        app.launch()

        app.tabBars.buttons["設定"].tap()
        let destination = app.buttons["workspaceModelReplyDemo"]
        for _ in 0..<4 where !destination.isHittable { app.swipeUp() }
        XCTAssertTrue(destination.isHittable)
        destination.tap()
        XCTAssertFalse(app.staticTexts["modelReplyDemoResult"].exists)
        app.buttons["runModelReplyDemo"].tap()

        let result = app.staticTexts["modelReplyDemoResult"]
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        XCTAssertEqual(result.label, "Synthetic fixture")
        XCTAssertTrue(app.staticTexts["Confirm directly"].exists)
        XCTAssertTrue(app.staticTexts["Yes, 3 works for me."].exists)
        XCTAssertTrue(app.staticTexts["Confirm and ask where to meet"].exists)
        XCTAssertFalse(app.buttons["Copy suggestion"].exists)
    }
}
