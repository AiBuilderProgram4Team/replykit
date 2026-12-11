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

    func testRemovingOneInstalledVersionRequiresSeparateConfirmation() throws {
        let app = try openSkills()
        let load = app.buttons["skillCatalogLoad"].firstMatch
        scrollTo(load, in: app)
        load.tap()
        let target = app.descendants(matching: .any)["skillCatalogPackage-confirm-a-plan"].firstMatch
        let retained = app.descendants(matching: .any)["skillCatalogPackage-keep-a-promise"].firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: 8))
        XCTAssertTrue(retained.exists)
        let review = app.buttons["skillRemovalReview-confirm-a-plan"].firstMatch
        let openConfirmation = app.buttons["skillRemovalOpenConfirmation"].firstMatch

        scrollTo(review, in: app)
        review.tap()
        let preview = app.descendants(matching: .any)["skillRemovalPreview"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 8))
        scrollTo(openConfirmation, in: app)
        openConfirmation.tap()
        let cancel = app.alerts.buttons["skillRemovalCancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 6))
        cancel.tap()
        XCTAssertTrue(target.exists)
        XCTAssertTrue(retained.exists)

        scrollTo(review, in: app, upwards: false)
        review.tap()
        XCTAssertTrue(preview.waitForExistence(timeout: 8))
        scrollTo(openConfirmation, in: app)
        openConfirmation.tap()
        let confirmation = app.alerts.firstMatch
        let confirm = confirmation.buttons["skillRemovalConfirm"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 6))
        XCTAssertTrue(confirmation.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "confirm-a-plan 2.1.0")).firstMatch.exists)
        confirm.tap()

        let completed = app.descendants(matching: .any)["skillRemovalCompleted"].firstMatch
        XCTAssertTrue(completed.waitForExistence(timeout: 8))
        XCTAssertFalse(target.exists)
        XCTAssertTrue(retained.exists)
    }

    private func openSkills() throws -> XCUIApplication {
        let app = XCUIApplication()
        for name in ["REPLYKIT_SKILL_OPERATOR_PORT", "REPLYKIT_SKILL_OPERATOR_TOKEN"] {
            app.launchEnvironment[name] = try XCTUnwrap(ProcessInfo.processInfo.environment[name])
        }
        app.launch()
        app.tabBars.buttons["技能"].tap()
        return app
    }

    private func openMarketplace() throws -> XCUIApplication {
        let app = try openSkills()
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
