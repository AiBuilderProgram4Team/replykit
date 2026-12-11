import XCTest

@MainActor
final class SkillMarketplaceUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testWithdrawnRevisionCannotBeInstalledAfterReview() throws {
        let app = try openMarketplace()
        let withdrawn = app.buttons["skillMarketplaceReview-clarify-a-meeting-1.0.0"].firstMatch
        scrollTo(withdrawn, in: app)
        withdrawn.tap()

        let preview = app.descendants(matching: .any)["skillArchivePreview"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 8))
        let install = app.buttons["skillArchiveInstall"].firstMatch
        scrollTo(install, in: app)
        install.tap()
        let confirm = app.alerts.buttons["skillArchiveConfirmInstall"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 6))
        confirm.tap()
        let failure = app.descendants(matching: .any)["skillArchiveFailure"].firstMatch
        scrollTo(failure, in: app)
        XCTAssertTrue(failure.label.contains("已下架"), failure.label)
        XCTAssertFalse(app.descendants(matching: .any)["skillArchiveInstalled"].exists)

        let browse = app.buttons["skillMarketplaceLoad"].firstMatch
        scrollTo(browse, in: app, upwards: false)
        browse.tap()
        let eligible = app.buttons["skillMarketplaceReview-review-a-boundary-1.0.0"].firstMatch
        XCTAssertTrue(eligible.waitForExistence(timeout: 8))
        XCTAssertFalse(withdrawn.exists)
    }

    func testReportingUsesAnExplicitReasonAndConfirmation() throws {
        let app = try openMarketplace()
        let report = app.buttons["skillMarketplaceReport-review-a-boundary-1.0.0"].firstMatch
        scrollTo(report, in: app)
        report.tap()

        let submit = app.buttons["skillMarketplaceReportSubmit"].firstMatch
        XCTAssertTrue(submit.waitForExistence(timeout: 6))
        XCTAssertFalse(submit.isEnabled)
        let abandoned = app.buttons["skillMarketplaceReportReason-security"].firstMatch
        XCTAssertTrue(abandoned.waitForExistence(timeout: 6))
        abandoned.tap()
        app.buttons["skillMarketplaceReportCancel"].firstMatch.tap()

        XCTAssertTrue(report.waitForExistence(timeout: 6))
        report.tap()
        XCTAssertTrue(submit.waitForExistence(timeout: 6))
        XCTAssertFalse(submit.isEnabled)
        app.buttons["skillMarketplaceReportReason-privacy"].firstMatch.tap()
        XCTAssertTrue(submit.isEnabled)
        submit.tap()
        let received = app.descendants(matching: .any)["skillMarketplaceReportReceived"].firstMatch
        XCTAssertTrue(received.waitForExistence(timeout: 8))
        app.buttons["skillMarketplaceReportDone"].firstMatch.tap()
        XCTAssertTrue(report.waitForExistence(timeout: 6))
        XCTAssertFalse(app.descendants(matching: .any)["skillArchiveInstalled"].exists)
    }

    private func openMarketplace() throws -> XCUIApplication {
        let app = XCUIApplication()
        for name in ["REPLYKIT_SKILL_OPERATOR_PORT", "REPLYKIT_SKILL_OPERATOR_TOKEN"] {
            app.launchEnvironment[name] = try XCTUnwrap(ProcessInfo.processInfo.environment[name])
        }
        app.launch()
        app.tabBars.buttons["技能"].tap()
        let browse = app.buttons["skillMarketplaceLoad"].firstMatch
        scrollTo(browse, in: app)
        browse.tap()
        let catalog = app.descendants(matching: .any)["skillMarketplaceList"].firstMatch
        XCTAssertTrue(catalog.waitForExistence(timeout: 8))
        return app
    }

    private func scrollTo(_ element: XCUIElement, in app: XCUIApplication, upwards: Bool = true) {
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
