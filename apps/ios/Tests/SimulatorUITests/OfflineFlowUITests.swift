import XCTest

@MainActor
final class OfflineFlowUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testScreenshotActionReviewsEditsAndReturnsPickedReply() throws {
        let replyKit = XCUIApplication()
        replyKit.launch()
        replyKit.terminate()
        let host = XCUIApplication(bundleIdentifier: "local.communication.synthetic-host")
        host.launchArguments = ["--prepare-share-reply-fixture"]
        host.launch()

        let composer = host.textFields["syntheticComposer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        XCTAssertEqual(composer.value as? String, "Hold this draft")
        openScreenshotAction(in: host)

        let excerpt = host.textViews["screenshotExcerpt"]
        XCTAssertTrue(excerpt.waitForExistence(timeout: 10))
        let question = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                (excerpt.value as? String)?.folding(options: .widthInsensitive, locale: Locale(identifier: "en_US_POSIX"))
                    .contains("MEET AT THREE?") == true
            },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [question], timeout: 10), .completed)

        let primary = host.buttons["screenshotCopyPrimary"]
        let alternate = host.buttons["screenshotCopyAlternate"]
        XCTAssertFalse(primary.exists)
        XCTAssertFalse(alternate.exists)
        excerpt.tap()
        excerpt.typeText(" TODAY")
        XCTAssertTrue((excerpt.value as? String)?.contains("TODAY") == true)
        finishEditing(using: "screenshotFinishEditing", in: host)
        let confirm = host.buttons["screenshotConfirm"]
        tapVisible(confirm, in: host)

        let confirmedExcerpt = host.staticTexts["screenshotConfirmedExcerpt"]
        XCTAssertTrue(confirmedExcerpt.waitForExistence(timeout: 5))
        let approvedText = confirmedExcerpt.label
        XCTAssertTrue(approvedText.contains("TODAY"))
        XCTAssertTrue(primary.waitForExistence(timeout: 8))
        XCTAssertTrue(alternate.exists)
        XCTAssertTrue(primary.label.contains("Let me check and get back to you."))
        XCTAssertTrue(alternate.label.contains("Is there anything you need me to confirm?"))
        XCTAssertNotEqual(replyKit.state, .runningForeground)

        host.buttons["screenshotModeUnderstand"].tap()
        let understanding = host.descendants(matching: .any)["screenshotUnderstanding"]
        XCTAssertTrue(understanding.waitForExistence(timeout: 5))
        XCTAssertTrue(understanding.label.contains("意圖"))
        XCTAssertTrue(understanding.label.contains("不確定"))

        let reviewMode = host.buttons["screenshotModeReview"]
        reviewMode.tap()
        let draft = host.textViews["screenshotDraft"]
        XCTAssertTrue(draft.waitForExistence(timeout: 5))
        draft.tap()
        let keyboard = host.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        draft.typeText("Reply right now.")
        XCTAssertEqual(draft.value as? String, "Reply right now.")
        scrollTo(reviewMode, in: host, upwards: false)
        reviewMode.tap()
        XCTAssertTrue(keyboard.wait(for: \.exists, toEqual: false, timeout: 5))
        XCTAssertEqual(draft.value as? String, "Reply right now.")
        let review = host.buttons["screenshotReviewDraft"]
        scrollTo(review, in: host, upwards: true)
        XCTAssertTrue(review.isEnabled)
        review.tap()
        let tone = host.descendants(matching: .any)["screenshotToneResult"]
        XCTAssertTrue(tone.waitForExistence(timeout: 5))
        XCTAssertTrue(tone.label.contains("催促"))

        let askMode = host.buttons["screenshotModeAsk"]
        scrollTo(askMode, in: host, upwards: false)
        askMode.tap()
        let unavailable = host.staticTexts["screenshotAskUnavailable"]
        let ask = host.buttons["screenshotAsk"]
        XCTAssertTrue(unavailable.waitForExistence(timeout: 5) || ask.exists)
        if unavailable.exists {
            XCTAssertFalse(ask.exists && ask.isEnabled)
        } else {
            XCTAssertTrue(host.textViews["screenshotQuestion"].exists)
            XCTAssertFalse(ask.isEnabled)
        }

        host.buttons["screenshotModeReply"].tap()
        let cloudSetup = host.buttons["screenshotConfigureCloud"]
        let cloudSettings = host.buttons["screenshotCloudSettings"]
        (cloudSetup.exists ? cloudSetup : cloudSettings).tap()
        let secureKey = host.secureTextFields["screenshotCloudAPIKey"]
        XCTAssertTrue(secureKey.waitForExistence(timeout: 5))
        XCTAssertFalse(host.buttons["screenshotCloudSaveKey"].isEnabled)
        turnOn(host.switches["screenshotCloudWorkspaceConfirmed"])
        turnOn(host.switches["screenshotCloudDedicatedKeyConfirmed"])
        secureKey.tap()
        secureKey.typeText("sk-or-fixture-not-an-openrouter-credential\n")
        let saveCloud = host.buttons["screenshotCloudSaveKey"]
        scrollTo(saveCloud, in: host, upwards: true)
        XCTAssertTrue(saveCloud.isEnabled)
        saveCloud.tap()

        let prepareCloud = host.buttons["screenshotPrepareCloudReply"]
        XCTAssertTrue(prepareCloud.waitForExistence(timeout: 5))
        prepareCloud.tap()
        let approvedExcerpt = host.staticTexts["screenshotCloudApprovedExcerpt"]
        XCTAssertTrue(approvedExcerpt.waitForExistence(timeout: 5))
        XCTAssertEqual(approvedExcerpt.label, approvedText)
        XCTAssertTrue(host.buttons["screenshotCloudConfirmRequest"].exists)
        host.buttons["screenshotCloudCancelRequest"].tap()
        XCTAssertTrue(prepareCloud.waitForExistence(timeout: 5))
        XCTAssertFalse(host.buttons["screenshotCopyCloudPrimary"].exists)

        host.buttons["screenshotModeAsk"].tap()
        let followup = host.textViews["screenshotQuestion"]
        XCTAssertTrue(followup.waitForExistence(timeout: 5))
        followup.tap()
        followup.typeText("Is this a confirmed time?")
        let prepareQuestion = host.buttons["screenshotPrepareCloudQuestion"]
        scrollTo(prepareQuestion, in: host, upwards: true)
        prepareQuestion.tap()
        let approvedQuestion = host.staticTexts["screenshotCloudApprovedQuestion"]
        XCTAssertTrue(approvedQuestion.waitForExistence(timeout: 5))
        XCTAssertEqual(approvedQuestion.label, "Is this a confirmed time?")
        host.buttons["screenshotCloudCancelRequest"].tap()

        cloudSettings.tap()
        let closeCloudSettings = host.buttons["screenshotCloudCloseSettings"]
        XCTAssertTrue(closeCloudSettings.wait(for: \.isHittable, toEqual: true, timeout: 5))
        let removeCloud = host.buttons["screenshotCloudRemoveKey"]
        scrollTo(removeCloud, in: host, upwards: true)
        removeCloud.tap()
        let confirmRemoval = host.buttons["screenshotCloudConfirmRemoveKey"]
        XCTAssertTrue(confirmRemoval.waitForExistence(timeout: 5))
        scrollTo(confirmRemoval, in: host, upwards: true)
        confirmRemoval.tap()
        XCTAssertTrue(host.staticTexts["screenshotCloudCredentialStatus"].label.contains("尚未設定"))
        closeCloudSettings.tap()
        host.buttons["screenshotModeReply"].tap()
        XCTAssertTrue(cloudSetup.waitForExistence(timeout: 5))

        let chosen = "Let me check and get back to you."
        scrollTo(primary, in: host, upwards: true)
        primary.tap()

        XCTAssertTrue(host.staticTexts["sameChatAfterShare"].waitForExistence(timeout: 10))
        XCTAssertEqual(host.state, .runningForeground)
        XCTAssertNotEqual(replyKit.state, .runningForeground)
        XCTAssertEqual(composer.value as? String, "Hold this draft")
        composer.tap()
        let systemPaste = host.buttons["pasteScreenshotReply"]
        XCTAssertTrue(systemPaste.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        systemPaste.tap()
        let allowPaste = host.buttons["Allow Paste"].firstMatch
        if allowPaste.waitForExistence(timeout: 2) { allowPaste.tap() }
        XCTAssertEqual(composer.value as? String, "Hold this draft " + chosen)
        XCTAssertNotEqual(replyKit.state, .runningForeground)
    }

    func testScreenshotActionSelectsOneSectionAndMapsItsSpeakers() {
        let replyKit = XCUIApplication()
        replyKit.launch()
        replyKit.terminate()
        let host = XCUIApplication(bundleIdentifier: "local.communication.synthetic-host")
        host.launchArguments = ["--prepare-share-reply-fixture", "--multi-section-screenshot"]
        host.launch()
        openScreenshotAction(in: host)

        let picker = host.descendants(matching: .any)["screenshotTranscriptSection"].firstMatch
        let excerpt = host.textViews["screenshotExcerpt"]
        let source = host.staticTexts["screenshotTranscriptSource"]
        let mapping = host.switches["screenshotTranscriptRightIsMe"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        XCTAssertFalse(excerpt.exists)
        XCTAssertFalse(mapping.exists)

        chooseScreenshotSection(1, in: host, picker: picker, expectedLabel: "片段 1 · COFFEE TODAY · 截圖 1/1 · 區塊 1/2")
        XCTAssertTrue(excerpt.waitForExistence(timeout: 5))
        XCTAssertEqual(excerpt.value as? String, "左側：COFFEE TODAY\n右側：AFTER LUNCH")
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        XCTAssertEqual(source.label, "截圖 1/1 · 區塊 1/2")
        XCTAssertEqual(mapping.value as? String, "0")

        chooseScreenshotSection(2, in: host, picker: picker, expectedLabel: "片段 2 · PROJECT UPDATE · 截圖 1/1 · 區塊 2/2")
        XCTAssertEqual(excerpt.value as? String, "左側：PROJECT UPDATE\n右側：READY SOON")
        XCTAssertEqual(source.label, "截圖 1/1 · 區塊 2/2")
        XCTAssertEqual(mapping.value as? String, "0")
        scrollTo(mapping, in: host, upwards: true)
        turnOn(mapping)
        XCTAssertEqual(excerpt.value as? String, "對方：PROJECT UPDATE\n我：READY SOON")

        scrollTo(excerpt, in: host, upwards: true)
        excerpt.tap()
        excerpt.typeText(" NOTE")
        XCTAssertTrue((excerpt.value as? String)?.contains("NOTE") == true)
        let coverage = host.staticTexts["screenshotTranscriptCoverage"]
        XCTAssertTrue(coverage.waitForExistence(timeout: 5))
        XCTAssertEqual(coverage.label, "以你編輯的文字為準，來源標示是原始截圖。")
        XCTAssertEqual(source.label, "截圖 1/1 · 區塊 2/2")
        XCTAssertEqual(host.state, .runningForeground)
        XCTAssertNotEqual(replyKit.state, .runningForeground)
    }

    func testScreenshotActionKeepsMultipleImagesInShareOrder() {
        let replyKit = XCUIApplication()
        replyKit.launch()
        replyKit.terminate()
        let host = XCUIApplication(bundleIdentifier: "local.communication.synthetic-host")
        host.launchArguments = ["--prepare-share-reply-fixture", "--multiple-screenshots"]
        host.launch()
        openScreenshotAction(in: host)

        let picker = host.descendants(matching: .any)["screenshotTranscriptSection"].firstMatch
        let excerpt = host.textViews["screenshotExcerpt"]
        let source = host.staticTexts["screenshotTranscriptSource"]
        XCTAssertTrue(picker.waitForExistence(timeout: 15), "Each supplied image needs its own review section")
        XCTAssertFalse(excerpt.exists)
        chooseScreenshotSection(1, in: host, picker: picker)
        XCTAssertTrue(excerpt.waitForExistence(timeout: 5))
        XCTAssertEqual((excerpt.value as? String)?.folding(options: .widthInsensitive, locale: nil), "MEET AT THREE?")
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        XCTAssertEqual(source.label, "截圖 1/2 · 區塊 1/1")
        chooseScreenshotSection(2, in: host, picker: picker)
        XCTAssertEqual((excerpt.value as? String)?.folding(options: .widthInsensitive, locale: nil), "FOLLOW UP TOMORROW?")
        XCTAssertEqual(source.label, "截圖 2/2 · 區塊 1/1")
        XCTAssertNotEqual(replyKit.state, .runningForeground)

        let confirm = host.buttons["screenshotConfirm"]
        scrollTo(confirm, in: host, upwards: true)
        tapVisible(confirm, in: host)
        let confirmedExcerpt = host.staticTexts["screenshotConfirmedExcerpt"]
        XCTAssertTrue(confirmedExcerpt.waitForExistence(timeout: 5))
        XCTAssertEqual(confirmedExcerpt.label.folding(options: .widthInsensitive, locale: nil), "FOLLOW UP TOMORROW?")
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        XCTAssertEqual(source.label, "截圖 2/2 · 區塊 1/1")
        XCTAssertEqual(host.state, .runningForeground)
        XCTAssertNotEqual(replyKit.state, .runningForeground)
    }

    func testModelReplyNeedsSharingApprovalAndExplicitCopy() {
        let app = XCUIApplication()
        app.launchArguments = ["--synthetic-openrouter-reply-flow"]
        app.launch()
        app.tabBars.buttons["設定"].tap()
        let account = app.buttons["workspaceOpenRouterSettings"]
        scrollTo(account, in: app, upwards: true)
        account.tap()
        let key = app.secureTextFields["openRouterAPIKey"]
        XCTAssertTrue(key.waitForExistence(timeout: 5))
        key.tap()
        key.typeText("sk-or-v1-" + String(repeating: "x", count: 32) + "\n")
        let retention = app.switches["openRouterNoPromptLogging"]
        scrollTo(retention, in: app, upwards: true)
        turnOn(retention)
        let limit = app.switches["openRouterDedicatedKeyLimit"]
        scrollTo(limit, in: app, upwards: true)
        turnOn(limit)
        let save = app.buttons["saveOpenRouterCredential"]
        scrollTo(save, in: app, upwards: true)
        XCTAssertTrue(save.isEnabled)
        save.tap()
        let credentialStatus = app.staticTexts["openRouterCredentialStatus"]
        scrollTo(credentialStatus, in: app, upwards: false)
        XCTAssertEqual(credentialStatus.label, "金鑰已儲存在此裝置")
        app.navigationBars.buttons.firstMatch.tap()
        app.tabBars.buttons["助理"].tap()
        stageContext(in: app)

        let model = app.buttons["workspaceModelReply"]
        scrollTo(model, in: app, upwards: false)
        model.tap()
        let draft = app.buttons["modelReplyCandidate1"]
        let review = app.buttons["reviewModelShare"]
        let approve = app.buttons["approveModelShare"]
        XCTAssertFalse(draft.exists)
        review.tap()
        XCTAssertTrue(app.staticTexts["modelShareExcerpt"].label.contains("SYNTHETIC: 3 PM?"))
        XCTAssertFalse(approve.isEnabled)
        app.buttons["cancelModelShare"].tap()
        XCTAssertFalse(draft.exists)

        review.tap()
        turnOn(app.switches["modelShareAttestation"])
        approve.tap()
        XCTAssertTrue(draft.waitForExistence(timeout: 12))
        XCTAssertTrue(draft.label.contains("SYNTHETIC: I’ll confirm and get back to you."))

        let host = XCUIApplication(bundleIdentifier: "local.communication.synthetic-host")
        let composer = activateReplyKitKeyboard(in: host)
        host.buttons["Reply"].tap()
        host.buttons["keyboardModelReplies"].tap()
        XCTAssertTrue(host.staticTexts["keyboardModelReplyPrimary"].label.contains("SYNTHETIC: I’ll confirm"))
        host.buttons["keyboardModelSelectPrimary"].tap()
        XCTAssertTrue(host.staticTexts["keyboardModelHandoffHint"].label.contains("AI 回覆"))
        XCTAssertEqual(composer.value as? String, "Synthetic composer")

        app.activate()
        let copy = app.buttons["copyModelReply"]
        scrollTo(copy, in: app, upwards: true)
        XCTAssertFalse(copy.isEnabled)
        scrollTo(draft, in: app, upwards: false)
        tapVisible(draft, in: app)
        scrollTo(copy, in: app, upwards: true)
        XCTAssertTrue(copy.isEnabled)
        tapVisible(copy, in: app)
        let copied = app.staticTexts["modelReplyCopied"]
        scrollTo(copied, in: app, upwards: true)
        XCTAssertTrue(copied.exists)

        host.activate()
        composer.tap()
        paste(in: host, composer: composer)
        XCTAssertEqual(composer.value as? String, "SYNTHETIC: I’ll confirm and get back to you.")

        app.activate()
        let revoke = app.buttons["revokeModelContext"]
        scrollTo(revoke, in: app, upwards: false)
        tapVisible(revoke, in: app)
        let revoked = app.staticTexts["modelReplyStatus"]
        scrollTo(revoked, in: app, upwards: true)
        XCTAssertEqual(revoked.label, "已撤銷這段對話。")
        XCTAssertFalse(draft.exists)
    }

    func testWorkspaceDestinationsExposeLocalToolsAndSettings() {
        let app = XCUIApplication()
        app.launch()

        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 5))
        tabs.buttons["對象"].tap()
        XCTAssertTrue(app.navigationBars["對象"].exists)
        app.buttons["workspacePeopleManage"].tap()
        app.buttons["newLocalConversation"].tap()
        XCTAssertTrue(app.staticTexts["localMemoryDisabled"].exists)
        app.navigationBars.buttons.firstMatch.tap()
        let recent = app.buttons["workspacePeopleRecent"]
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        recent.tap()
        XCTAssertTrue(app.staticTexts["localMemoryDisabled"].exists)
        app.navigationBars.buttons.firstMatch.tap()

        tabs.buttons["技能"].tap()
        let skill = app.buttons["workspaceSkillReview"]
        XCTAssertTrue(skill.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["workspaceSkillReviewDetail"].exists)
        skill.tap()
        XCTAssertTrue(app.staticTexts["workspaceSkillReviewDetail"].exists)

        tabs.buttons["設定"].tap()
        XCTAssertTrue(app.staticTexts["workspaceInferenceMode"].exists)
        let selfHosted = app.descendants(matching: .any)["workspaceSelfHostedStatus"].firstMatch
        scrollTo(selfHosted, in: app, upwards: true)
        XCTAssertEqual(selfHosted.value as? String, "尚未檢查")
        let checkGateway = app.buttons["workspaceSelfHostedCheck"]
        scrollTo(checkGateway, in: app, upwards: true)
        checkGateway.tap()
        let completed = NSPredicate(format: "value IN %@", ["閘道可連線", "閘道無法連線"])
        expectation(for: completed, evaluatedWith: selfHosted)
        waitForExpectations(timeout: 6)
        let managed = app.descendants(matching: .any)["workspaceManagedStatus"].firstMatch
        scrollTo(managed, in: app, upwards: true)
        XCTAssertEqual(managed.value as? String, "尚未開通")
        scrollTo(app.buttons["workspaceSettingsGuide"], in: app, upwards: true)
        app.buttons["workspaceSettingsGuide"].tap()
        XCTAssertTrue(app.staticTexts["workspaceHelpTitle"].waitForExistence(timeout: 5))
        app.buttons["closeWorkspaceHelp"].tap()

        tabs.buttons["助理"].tap()
        XCTAssertTrue(app.staticTexts["workspaceTitle"].exists)
        XCTAssertTrue(app.textViews["contextInput"].exists)
    }

    func testBuiltInSkillRunsAfterConfirmedContext() {
        let app = XCUIApplication()
        app.launch()
        let revoke = app.buttons["revokeContext"]
        if revoke.exists {
            scrollTo(revoke, in: app, upwards: true)
            tapVisible(revoke, in: app)
        }
        app.tabBars.buttons["技能"].tap()
        app.buttons["workspaceSkillUnderstand"].tap()
        let useSkill = app.buttons["workspaceUseSkillUnderstand"]
        XCTAssertTrue(useSkill.waitForExistence(timeout: 5))
        useSkill.tap()

        let selectedSkill = app.staticTexts["workspaceSelectedSkill"]
        XCTAssertTrue(selectedSkill.waitForExistence(timeout: 5))
        XCTAssertTrue(selectedSkill.label.contains("理解對話"))
        let suggestion = app.descendants(matching: .any)["offlineSuggestion"].firstMatch
        XCTAssertFalse(suggestion.exists)
        stageContext(in: app)
        XCTAssertTrue(suggestion.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["suggestionUnderstand"].isSelected)

        app.tabBars.buttons["技能"].tap()
        app.buttons["workspaceSkillReview"].tap()
        app.buttons["workspaceUseSkillReview"].tap()
        XCTAssertTrue(app.buttons["suggestionReview"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["suggestionReview"].isSelected)
    }

    func testPeopleCanCreateAContactAndOrganizeWithExplicitConsent() {
        let host = XCUIApplication(bundleIdentifier: "local.communication.synthetic-host")
        host.launchArguments = ["--prepare-import-fixture"]
        host.launch()
        let app = XCUIApplication()
        app.launch()
        let name = "Demo Sam " + UUID().uuidString.prefix(6)
        app.tabBars.buttons["對象"].tap()
        app.buttons["addLocalPerson"].tap()
        let nameField = app.alerts.firstMatch.textFields.firstMatch
        XCTAssertTrue(nameField.waitForExistence(timeout: 5))
        nameField.tap()
        nameField.typeText(name)
        app.alerts.buttons["新增"].tap()
        let contact = app.staticTexts[name]
        XCTAssertTrue(contact.waitForExistence(timeout: 5))
        contact.tap()

        let input = app.descendants(matching: .any)["personMemoryInput"].firstMatch
        XCTAssertFalse(input.exists)
        turnOn(app.switches["organizePersonMemory"])
        XCTAssertTrue(input.waitForExistence(timeout: 5), app.debugDescription)
        input.tap()
        input.typeText("Meet at the library on Friday at 3 pm. I prefer short messages.")
        finishEditing(using: "personMemoryFinishEditing", in: app)
        let confirm = app.buttons["確認片段屬於此對象並整理"]
        tapVisible(confirm, in: app)
        let result = app.staticTexts["personMemoryStatus"]
        XCTAssertTrue(result.waitForExistence(timeout: 30))
        if result.label.contains("Apple Intelligence") {
            XCTContext.runActivity(named: "Unavailable model leaves local memory empty") { _ in
                XCTAssertTrue(app.staticTexts["目前沒有本機紀錄。"].exists)
            }
        } else {
            XCTContext.runActivity(named: "On-device model saved categorized memory with provenance") { _ in
                XCTAssertTrue(result.label.contains("已整理到"), result.label)
                let entry = app.descendants(matching: .any)["personMemoryEntry"].firstMatch
                scrollTo(entry, in: app, upwards: true)
                let provenance = app.staticTexts.containing(
                    NSPredicate(format: "label CONTAINS %@", "模型整理待確認")
                ).firstMatch
                XCTAssertTrue(provenance.waitForExistence(timeout: 5))
            }
        }
        chooseSyntheticSessionImage(in: app, using: "personMemoryImportImage")
        XCTAssertTrue(input.waitForExistence(timeout: 8))
        let recognized = NSPredicate { _, _ in
            guard let value = input.value as? String else { return false }
            return value.contains("SYNTHETIC FILE TEST") && value.contains("SYNTHETIC HIDDEN BOTTOM")
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: recognized, object: nil)], timeout: 8),
                       .completed)

        let remove = app.buttons["移除此對象及其記憶"]
        scrollTo(remove, in: app, upwards: true)
        tapVisible(remove, in: app)
        app.buttons["移除"].tap()
        XCTAssertTrue(app.buttons["addLocalPerson"].waitForExistence(timeout: 5))
        XCTAssertFalse(contact.exists)
    }

    func testScreenshotShareCreatesPersonAndSavesConfirmedExcerpt() {
        let app = openNewPersonWithSavedScreenshot()
        let saved = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "已儲存截圖文字")).firstMatch
        scrollTo(saved, in: app, upwards: true)
        XCTAssertTrue(saved.exists)
        let excerpt = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "MEET AT THREE")).firstMatch
        XCTAssertTrue(excerpt.exists)
    }

    func testPersonMemoryReviewUsesSavedExcerptAndOpensEvidence() {
        let app = openNewPersonWithSavedScreenshot()
        let review = app.buttons["personMemoryReview"]
        scrollTo(review, in: app, upwards: true)
        XCTAssertEqual(review.label, "回顧全部已保存的對話")
        tapVisible(review, in: app)
        XCTAssertTrue(app.navigationBars["互動回顧"].waitForExistence(timeout: 5), app.debugDescription)
        let analyze = app.buttons["personMemoryAnalyzeReview"]
        XCTAssertTrue(analyze.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["personMemoryReviewSource1"].exists)
        analyze.tap()

        let source = app.buttons.matching(identifier: "personMemoryReviewSource1").firstMatch
        let status = app.staticTexts["personMemoryReviewStatus"]
        let finished = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            source.exists || status.exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [finished], timeout: 45), .completed, app.debugDescription)
        if status.exists {
            XCTAssertEqual(status.label, "這台裝置目前無法使用 Apple Intelligence 進行本機回顧。")
            print("Person memory review: native unavailable state.")
        } else {
            XCTAssertTrue(app.staticTexts["1 筆已保存的片段・0 條已確認的引文"].exists)
            scrollTo(source, in: app, upwards: true)
            source.tap()
            let excerpt = app.staticTexts["personMemoryReviewSourceText"]
            scrollTo(excerpt, in: app, upwards: true)
            XCTAssertTrue(excerpt.label.localizedCaseInsensitiveContains("MEET AT THREE"), excerpt.label)
            print("Person memory review: native result and saved evidence opened.")
        }
    }

    private func openNewPersonWithSavedScreenshot() -> XCUIApplication {
        let app = XCUIApplication()
        app.launch()
        let personName = "Synthetic New " + UUID().uuidString.prefix(6)
        let host = XCUIApplication(bundleIdentifier: "local.communication.synthetic-host")
        host.launchArguments = ["--prepare-share-reply-fixture"]
        host.launch()
        openScreenshotAction(in: host)

        let add = host.buttons["screenshotAddPerson"]
        XCTAssertTrue(add.waitForExistence(timeout: 8), "The share panel must offer creation with an empty People roster.")
        scrollTo(add, in: host, upwards: true)
        add.tap()
        let name = host.alerts.textFields.firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText(personName)
        host.alerts.buttons["新增並選取"].tap()

        let confirm = host.buttons["screenshotConfirm"]
        scrollTo(confirm, in: host, upwards: true)
        tapVisible(confirm, in: host)
        let status = host.staticTexts["screenshotPeopleMemoryStatus"]
        XCTAssertTrue(status.waitForExistence(timeout: 8))
        XCTAssertTrue(status.label.contains("已加密暫存") && status.label.contains(personName), status.label)
        XCTAssertNotEqual(app.state, .runningForeground)
        host.buttons["screenshotCancel"].tap()

        app.terminate()
        app.launch()
        app.tabBars.buttons["對象"].tap()
        let person = app.staticTexts[personName]
        XCTAssertTrue(person.waitForExistence(timeout: 8), app.debugDescription)
        person.tap()
        return app
    }

    func testPeopleExportRequiresTheNamedPersonAndAnExplicitDestination() {
        let app = XCUIApplication()
        app.launch()
        let personName = "Synthetic Export " + UUID().uuidString.prefix(6)
        let host = XCUIApplication(bundleIdentifier: "local.communication.synthetic-host")
        host.launchArguments = ["--prepare-share-reply-fixture"]
        host.launch()
        openScreenshotAction(in: host)

        let add = host.buttons["screenshotAddPerson"]
        XCTAssertTrue(add.waitForExistence(timeout: 8), "The share panel must offer creation with an empty People roster.")
        scrollTo(add, in: host, upwards: true)
        add.tap()
        let name = host.alerts.textFields.firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText(personName)
        host.alerts.buttons["新增並選取"].tap()

        let confirm = host.buttons["screenshotConfirm"]
        scrollTo(confirm, in: host, upwards: true)
        tapVisible(confirm, in: host)
        let status = host.staticTexts["screenshotPeopleMemoryStatus"]
        XCTAssertTrue(status.waitForExistence(timeout: 8))
        XCTAssertTrue(status.label.contains("已加密暫存") && status.label.contains(personName), status.label)
        XCTAssertNotEqual(app.state, .runningForeground)
        host.buttons["screenshotCancel"].tap()

        app.terminate()
        app.launch()
        app.tabBars.buttons["對象"].tap()
        let person = app.staticTexts[personName]
        XCTAssertTrue(person.waitForExistence(timeout: 8), app.debugDescription)
        person.tap()
        let export = app.buttons["exportPersonMemory"]
        scrollTo(export, in: app, upwards: true)
        let confirmation = app.alerts["匯出 \(personName) 的對話紀錄？"]
        let done = app.staticTexts["personMemoryExportComplete"]
        export.tap()
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        let disclosure = confirmation.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "所有仍可存取的紀錄")).firstMatch
        XCTAssertTrue(disclosure.exists)
        XCTAssertTrue(disclosure.label.contains("已複製的回覆"))
        XCTAssertTrue(disclosure.label.contains("待確認的整理內容"))
        XCTAssertTrue(disclosure.label.contains("對話及引用可直接讀取"))
        confirmation.buttons["取消"].tap()
        XCTAssertFalse(done.exists)

        export.tap()
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons["選擇儲存資料夾"].tap()
        saveExportInLocalFiles(app)
        XCTAssertTrue(done.waitForExistence(timeout: 8))
    }

    func testPeopleSearchFindsOnlyMatchingSavedScreenshotText() {
        let app = XCUIApplication()
        app.launch()
        let personName = "Synthetic Search " + UUID().uuidString.prefix(6)
        let host = XCUIApplication(bundleIdentifier: "local.communication.synthetic-host")
        host.launchArguments = ["--prepare-share-reply-fixture"]
        host.launch()
        openScreenshotAction(in: host)

        let add = host.buttons["screenshotAddPerson"]
        XCTAssertTrue(add.waitForExistence(timeout: 8))
        scrollTo(add, in: host, upwards: true)
        add.tap()
        let name = host.alerts.textFields.firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText(personName)
        host.alerts.buttons["新增並選取"].tap()
        let confirm = host.buttons["screenshotConfirm"]
        scrollTo(confirm, in: host, upwards: true)
        tapVisible(confirm, in: host)
        let pending = host.staticTexts["screenshotPeopleMemoryStatus"]
        XCTAssertTrue(pending.waitForExistence(timeout: 8))
        XCTAssertTrue(pending.label.contains("已加密暫存") && pending.label.contains(personName), pending.label)
        host.buttons["screenshotCancel"].tap()

        app.terminate()
        app.launch()
        app.tabBars.buttons["對象"].tap()
        let person = app.staticTexts[personName]
        XCTAssertTrue(person.waitForExistence(timeout: 8), app.debugDescription)
        person.tap()

        let organize = app.switches["organizePersonMemory"]
        XCTAssertTrue(organize.waitForExistence(timeout: 5))
        XCTAssertEqual(organize.value as? String, "1")
        organize.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)).tap()
        XCTAssertEqual(organize.value as? String, "0")

        let keyword = app.textFields["personMemorySearchQuery"]
        scrollTo(keyword, in: app, upwards: true)
        keyword.tap()
        keyword.typeText("NO SUCH KEYWORD\n")
        let empty = app.staticTexts["personMemoryEmpty"]
        scrollTo(empty, in: app, upwards: true)
        XCTAssertEqual(empty.label, "沒有符合的對話紀錄。")
        XCTAssertFalse(app.descendants(matching: .any)["personMemoryEntry"].exists)

        let clear = app.buttons["personMemoryClearSearch"]
        scrollTo(clear, in: app, upwards: false)
        clear.tap()
        scrollTo(keyword, in: app, upwards: false)
        keyword.tap()
        keyword.typeText("THREE\n")
        let original = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "已儲存截圖文字")).firstMatch
        scrollTo(original, in: app, upwards: true)
        XCTAssertTrue(original.exists)
        XCTAssertFalse(empty.exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "MEET AT THREE")).firstMatch.exists)
    }

    func testScreenshotShareCanSaveAfterViewingReplies() {
        let app = XCUIApplication()
        app.launch()
        let personName = "Synthetic Later " + UUID().uuidString.prefix(6)
        let host = XCUIApplication(bundleIdentifier: "local.communication.synthetic-host")
        host.launchArguments = ["--prepare-share-reply-fixture"]
        host.launch()
        openScreenshotAction(in: host)

        let confirm = host.buttons["screenshotConfirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 8))
        scrollTo(confirm, in: host, upwards: true)
        confirm.tap()
        let options = host.buttons.matching(NSPredicate(format: "label CONTAINS %@", "儲存到對象")).firstMatch
        XCTAssertTrue(options.waitForExistence(timeout: 8), host.debugDescription)
        XCTAssertFalse(host.staticTexts["screenshotPeopleMemoryStatus"].exists)
        options.tap()
        let add = host.buttons["screenshotAddPerson"]
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        add.tap()
        let name = host.alerts.textFields.firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText(personName)
        host.alerts.buttons["新增並選取"].tap()

        let save = host.buttons["screenshotArchiveConversation"]
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        save.tap()
        let status = host.staticTexts["screenshotPeopleMemoryStatus"]
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertTrue(status.label.contains("已加密暫存") && status.label.contains(personName))
        XCTAssertFalse(save.exists)
        XCTAssertNotEqual(app.state, .runningForeground)
    }

    func testScreenshotShareCanSelectAnAuthorizedPersonWithoutOpeningReplyKit() {
        let app = XCUIApplication()
        app.launch()
        let personName = "Synthetic Share " + UUID().uuidString.prefix(6)
        app.tabBars.buttons["對象"].tap()
        app.buttons["addLocalPerson"].tap()
        let name = app.alerts.textFields.firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText(personName)
        app.alerts.buttons["新增"].tap()
        let person = app.staticTexts[personName]
        XCTAssertTrue(person.waitForExistence(timeout: 5))
        person.tap()
        turnOn(app.switches["organizePersonMemory"])

        let host = XCUIApplication(bundleIdentifier: "local.communication.synthetic-host")
        host.launchArguments = ["--prepare-share-reply-fixture"]
        host.launch()
        openScreenshotAction(in: host)
        let excerpt = host.textViews["screenshotExcerpt"]
        XCTAssertTrue(excerpt.waitForExistence(timeout: 8))
        excerpt.tap()
        excerpt.typeText("\nI prefer short messages. Meet at the library Friday at 3.")
        let picker = host.descendants(matching: .any)["screenshotPeoplePicker"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 8))
        scrollTo(picker, in: host, upwards: true)
        picker.tap()
        let option = host.buttons[personName].firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 5))
        option.tap()
        XCTAssertTrue(host.staticTexts["確認後，會將這次取得的文字加密保存在這台裝置。"].exists)
        XCTAssertNotEqual(app.state, .runningForeground)
        let confirm = host.buttons["screenshotConfirm"]
        scrollTo(confirm, in: host, upwards: true)
        confirm.tap()
        let status = host.staticTexts["screenshotPeopleMemoryStatus"]
        let complete = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard status.exists else { return false }
            return status.label.contains("已加密暫存") && status.label.contains(personName)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [complete], timeout: 8), .completed, host.debugDescription)
        XCTAssertNotEqual(app.state, .runningForeground)
        host.buttons["screenshotCancel"].tap()
        app.terminate()
        app.launch()
        app.tabBars.buttons["對象"].tap()
        app.staticTexts[personName].tap()
        let saved = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "已儲存截圖文字")).firstMatch
        scrollTo(saved, in: app, upwards: true)
        XCTAssertTrue(saved.exists, app.debugDescription)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "I prefer short messages.")).firstMatch.exists)
    }

    func testReplyKitHomeExplainsTheFirstReply() {
        let app = XCUIApplication()
        app.launch()

        let title = app.staticTexts["workspaceTitle"]
        XCTAssertTrue(title.waitForExistence(timeout: 5), "The first screen should identify ReplyKit.")
        XCTAssertEqual(title.label, "ReplyKit")
        let stage = app.buttons["stageContext"]
        scrollTo(stage, in: app, upwards: true)
        XCTAssertEqual(stage.label, "確認這段對話")
        XCTAssertFalse(stage.isEnabled)

        app.buttons["workspaceHelp"].tap()
        XCTAssertTrue(app.staticTexts["workspaceHelpTitle"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["即時擷取尚未開放"].exists)
        XCTAssertTrue(app.staticTexts["可在首頁貼入對話，或在「對話整理」匯入截圖。"].exists)
        app.buttons["closeWorkspaceHelp"].tap()
        XCTAssertTrue(title.exists)
    }

    func testHomeOffersPasteAndScreenshotImportBeforeScrolling() {
        let app = XCUIApplication()
        app.launch()

        let paste = app.buttons["workspacePasteConversation"]
        XCTAssertTrue(paste.waitForExistence(timeout: 5), "The assistant should offer explicit paste on its first screen")
        XCTAssertEqual(paste.label, "貼上聊天紀錄")
        let screenshot = app.buttons["localSession"]
        XCTAssertEqual(screenshot.label, "匯入聊天截圖")
        XCTAssertTrue(screenshot.isHittable)
    }

    func testClipboardImportAsksBeforeReplacingAnUnconfirmedDraft() {
        let app = XCUIApplication()
        app.launch()
        stageContext(in: app)
        let copy = app.buttons["copyStagedText"]
        scrollTo(copy, in: app, upwards: true)
        copy.tap()
        XCTAssertTrue(app.staticTexts["contextStatus"].label.contains("已複製對話"))

        let editor = app.textViews["contextInput"]
        scrollTo(editor, in: app, upwards: false)
        editor.tap()
        editor.typeText("Pending test draft")
        XCTAssertEqual(app.staticTexts["contextStatus"].label, "請核對文字後再確認。")

        let paste = app.buttons["workspacePasteConversation"]
        scrollTo(paste, in: app, upwards: false)
        XCTAssertTrue(paste.isEnabled, "The system Paste control should recognize the copied plain text")
        tapVisible(paste, in: app)
        let replacement = app.alerts["取代目前草稿？"]
        XCTAssertTrue(replacement.waitForExistence(timeout: 5))
        replacement.buttons["取消"].tap()
        XCTAssertEqual(editor.value as? String, "Pending test draft")
        XCTAssertTrue(app.buttons["revokeContext"].exists)

        paste.tap()
        replacement.buttons["取代草稿"].tap()
        XCTAssertEqual(editor.value as? String, "SYNTHETIC: 3 PM?")
        XCTAssertFalse(app.buttons["revokeContext"].exists)
        XCTAssertFalse(app.buttons["suggestionReply"].isEnabled)
    }

    func testUnconfirmedDraftCannotUseAnEarlierConversation() {
        let app = XCUIApplication()
        app.launch()
        stageContext(in: app)
        let reply = app.buttons["suggestionReply"]
        scrollTo(reply, in: app, upwards: true)
        XCTAssertTrue(reply.isEnabled)
        reply.tap()
        XCTAssertTrue(app.buttons["primaryReply"].exists)

        let input = app.textViews["contextInput"]
        scrollTo(input, in: app, upwards: false)
        input.tap()
        input.typeText("New synthetic statement")
        XCTAssertFalse(app.buttons["primaryReply"].exists)
        XCTAssertFalse(reply.isEnabled)
        XCTAssertFalse(app.buttons["copyStagedText"].isEnabled)

        let stage = app.buttons["stageContext"]
        scrollTo(stage, in: app, upwards: true)
        stage.tap()
        scrollTo(reply, in: app, upwards: true)
        XCTAssertTrue(reply.isEnabled)
        reply.tap()
        let primary = app.buttons["primaryReply"]
        scrollTo(primary, in: app, upwards: true)
        XCTAssertTrue(primary.label.contains("Thanks for the update."))
    }

    func testLocalMemoryRequiresOptInAndRevocationPersists() {
        let app = XCUIApplication()
        app.launch()

        let memory = app.buttons["localMemory"].firstMatch
        scrollTo(memory, in: app, upwards: true)
        memory.tap()
        app.buttons["newLocalConversation"].tap()
        XCTAssertTrue(app.staticTexts["localMemoryDisabled"].exists)
        XCTAssertFalse(app.textFields["preferenceValue"].exists)
        app.buttons["enableLocalMemory"].tap()

        let value = app.textFields["preferenceValue"]
        scrollTo(value, in: app, upwards: true)
        value.tap()
        value.typeText("SYNTHETIC brief replies")
        let evidence = app.textFields["preferenceEvidence"]
        evidence.tap()
        evidence.typeText("SYNTHETIC manual choice")
        let save = app.buttons["savePreference"]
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

        let revoke = app.buttons["revokeLocalMemory"]
        scrollTo(revoke, in: app, upwards: false)
        revoke.tap()
        XCTAssertTrue(app.staticTexts["localMemoryDisabled"].exists)
        XCTAssertFalse(saved.exists)
    }

    func testLocalMemoryRecordsAndRemovesAnExplicitConflict() {
        let app = XCUIApplication()
        app.launch()
        let memory = app.buttons["localMemory"].firstMatch
        scrollTo(memory, in: app, upwards: true)
        memory.tap()
        app.buttons["newLocalConversation"].tap()
        app.buttons["enableLocalMemory"].tap()

        let preferences = [("SYNTHETIC morning", "Observed once"), ("SYNTHETIC evening", "Confirmed later")]
        for (value, evidence) in preferences {
            let valueField = app.textFields["preferenceValue"]
            scrollTo(valueField, in: app, upwards: false)
            valueField.tap()
            valueField.typeText(value)
            let evidenceField = app.textFields["preferenceEvidence"]
            evidenceField.tap()
            evidenceField.typeText(evidence)
            let save = app.buttons["savePreference"]
            scrollTo(save, in: app, upwards: true)
            save.tap()
        }

        for (index, pickerName) in ["firstLocalPreferenceConflictChoice", "secondLocalPreferenceConflictChoice"].enumerated() {
            let picker = app.buttons[pickerName]
            scrollTo(picker, in: app, upwards: true)
            picker.tap()
            let option = app.buttons["\(preferences[index].0) · \(preferences[index].1)"].firstMatch
            XCTAssertTrue(option.waitForExistence(timeout: 5))
            option.tap()
        }
        let mark = app.buttons["recordLocalPreferenceConflict"]
        scrollTo(mark, in: app, upwards: true)
        XCTAssertTrue(mark.isEnabled)
        mark.tap()
        let remove = app.buttons["removeLocalPreferenceConflict"]
        scrollTo(remove, in: app, upwards: true)
        remove.tap()
        XCTAssertFalse(remove.exists)
        for (value, _) in preferences {
            let saved = app.staticTexts[value].firstMatch
            scrollTo(saved, in: app, upwards: false)
            XCTAssertTrue(saved.exists)
        }
    }

    func testLocalMemorySearchAndEvidenceCorrectionRequireConfirmation() {
        let app = XCUIApplication()
        app.launch()
        let memory = app.buttons["localMemory"].firstMatch
        scrollTo(memory, in: app, upwards: true)
        memory.tap()
        app.buttons["newLocalConversation"].tap()
        app.buttons["enableLocalMemory"].tap()

        let value = app.textFields["preferenceValue"]
        scrollTo(value, in: app, upwards: true)
        value.tap()
        value.typeText("SYNTHETIC prefer afternoon")
        let evidence = app.textFields["preferenceEvidence"]
        evidence.tap()
        evidence.typeText("SYNTHETIC observed timing")
        let save = app.buttons["savePreference"]
        scrollTo(save, in: app, upwards: true)
        save.tap()

        let query = app.textFields["localMemoryQuery"]
        scrollTo(query, in: app, upwards: true)
        query.tap()
        query.typeText("observed\n")
        let original = app.staticTexts["SYNTHETIC observed timing"]
        scrollTo(original, in: app, upwards: true)

        let editEvidence = app.buttons["editLocalMemoryEvidence"]
        scrollTo(editEvidence, in: app, upwards: true)
        editEvidence.tap()
        app.swipeDown()
        scrollTo(evidence, in: app, upwards: false)
        evidence.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        evidence.typeText(" confirmed")
        let replacement = evidence.value as? String ?? ""
        XCTAssertTrue(replacement.contains("confirmed"))
        XCTAssertTrue(replacement.contains("observed"))
        evidence.typeText("\n")

        let confirmation = app.alerts["更正這項偏好的依據？"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        XCTAssertTrue(confirmation.staticTexts["有 1 筆偏好使用舊依據。更正後，只保留本次確認的偏好，到期日不變。"].exists)
        confirmation.buttons["更正依據並保留這項偏好"].firstMatch.tap()
        let updated = app.staticTexts[replacement]
        scrollTo(updated, in: app, upwards: true)
        XCTAssertFalse(original.exists)
    }

    func testLocalMemoryExportRequiresConfirmationAndADestination() {
        let app = XCUIApplication()
        app.launch()
        let memory = app.buttons["localMemory"].firstMatch
        scrollTo(memory, in: app, upwards: true)
        memory.tap()
        app.buttons["newLocalConversation"].tap()
        XCTAssertFalse(app.buttons["exportLocalPreferences"].exists)
        app.buttons["enableLocalMemory"].tap()

        let value = app.textFields["preferenceValue"]
        scrollTo(value, in: app, upwards: true)
        value.tap()
        value.typeText("SYNTHETIC export preference")
        let evidence = app.textFields["preferenceEvidence"]
        evidence.tap()
        evidence.typeText("SYNTHETIC export source\n")
        let saved = app.staticTexts["SYNTHETIC export preference"]
        scrollTo(saved, in: app, upwards: true)

        let export = app.buttons["exportLocalPreferences"]
        scrollTo(export, in: app, upwards: true)
        let confirmation = app.alerts["匯出這段對話的偏好？"]
        export.tap()
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons["取消"].tap()
        XCTAssertFalse(app.staticTexts["localPreferenceExportComplete"].exists)

        export.tap()
        confirmation.buttons["選擇儲存資料夾"].tap()
        saveExportInLocalFiles(app)
        XCTAssertTrue(app.staticTexts["localPreferenceExportComplete"].waitForExistence(timeout: 8))
    }

    func testLocalCommunicationGoalExportRequiresConfirmationAndWritesToLocalFiles() {
        let app = XCUIApplication()
        app.launch()
        let memory = app.buttons["localMemory"].firstMatch
        scrollTo(memory, in: app, upwards: true)
        memory.tap()
        app.buttons["newLocalConversation"].tap()
        let export = app.buttons["exportLocalCommunicationGoals"]
        XCTAssertFalse(export.exists)
        app.buttons["enableLocalMemory"].tap()

        let goals = app.buttons["localCommunicationGoals"].firstMatch
        scrollTo(goals, in: app, upwards: true)
        goals.tap()
        let value = app.textFields["localCommunicationGoalValue"]
        scrollTo(value, in: app, upwards: true)
        value.tap()
        value.typeText("SYNTHETIC local Files goal")
        let evidence = app.textFields["localCommunicationGoalEvidence"]
        scrollTo(evidence, in: app, upwards: true)
        evidence.tap()
        evidence.typeText("SYNTHETIC Files goal evidence")
        let save = app.buttons["saveLocalCommunicationGoal"]
        scrollTo(save, in: app, upwards: true)
        save.tap()

        scrollTo(export, in: app, upwards: true)
        let confirmation = app.alerts["匯出這段對話的溝通目標？"]
        let done = app.staticTexts["localCommunicationGoalExportComplete"]
        export.tap()
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons["取消"].tap()
        XCTAssertFalse(done.exists)

        export.tap()
        confirmation.buttons["選擇儲存資料夾"].tap()
        saveExportInLocalFiles(app)
        XCTAssertTrue(done.waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["localPreferenceExportComplete"].exists)
    }

    private func saveExportInLocalFiles(_ app: XCUIApplication) {
        let localDirectory = app.otherElements.matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "DOC.browsingRoot Source: com.apple.FileProvider.LocalStorage,"
        )).firstMatch
        let onDevice = app.staticTexts["On My iPhone"].firstMatch
        if !localDirectory.exists {
            let browseTab = app.tabBars.buttons["Browse"].firstMatch
            if browseTab.waitForExistence(timeout: 4), !browseTab.isSelected, browseTab.isHittable {
                browseTab.tap()
            }
        }
        if !localDirectory.exists {
            if !onDevice.waitForExistence(timeout: 2) {
                let locations = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@",
                                                                  "BackButton", "Browse")).firstMatch
                if locations.waitForExistence(timeout: 4), locations.isHittable { locations.tap() }
            }
            XCTAssertTrue(onDevice.waitForExistence(timeout: 8))
            onDevice.tap()
        }
        XCTAssertTrue(localDirectory.waitForExistence(timeout: 8))
        let open = app.buttons["Open"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        open.tap()
    }

    func testLocalMemoryForgettingWaitsForExplicitChoice() {
        let app = XCUIApplication()
        app.launch()
        let memory = app.buttons["localMemory"].firstMatch
        scrollTo(memory, in: app, upwards: true)
        memory.tap()
        app.buttons["newLocalConversation"].tap()
        app.buttons["enableLocalMemory"].tap()

        let value = app.textFields["preferenceValue"]
        scrollTo(value, in: app, upwards: true)
        value.tap()
        value.typeText("SYNTHETIC removable preference")
        let evidence = app.textFields["preferenceEvidence"]
        evidence.tap()
        evidence.typeText("SYNTHETIC removable source\n")
        let saved = app.staticTexts["SYNTHETIC removable preference"]
        scrollTo(saved, in: app, upwards: true)

        let forget = app.buttons["forgetLocalPreference"]
        scrollTo(forget, in: app, upwards: true)
        forget.tap()
        let alert = app.alerts["移除這項記憶？"]
        let cancel = alert.buttons["cancelLocalPreferenceForgetting"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["有 1 筆偏好使用這項依據。移除依據時，這些偏好也會移除。"].exists)
        cancel.tap()
        XCTAssertTrue(saved.exists)
        forget.tap()
        let onlyPreference = alert.buttons["forgetOnlyLocalPreference"].firstMatch
        XCTAssertTrue(onlyPreference.waitForExistence(timeout: 5))
        onlyPreference.tap()
        XCTAssertFalse(saved.exists)
        XCTAssertFalse(app.staticTexts["SYNTHETIC removable source"].exists)
    }

    func testLocalCommunicationGoalsCanBeEditedAndRemovedWithoutChangingPreferences() throws {
        let app = XCUIApplication()
        app.launch()
        let memory = app.buttons["localMemory"].firstMatch
        scrollTo(memory, in: app, upwards: true)
        memory.tap()
        app.buttons["newLocalConversation"].tap()
        XCTAssertFalse(app.textFields["localCommunicationGoalValue"].exists)
        app.buttons["enableLocalMemory"].tap()

        let preference = app.textFields["preferenceValue"]
        scrollTo(preference, in: app, upwards: true)
        preference.tap()
        preference.typeText("SYNTHETIC separate preference")
        let preferenceEvidence = app.textFields["preferenceEvidence"]
        preferenceEvidence.tap()
        preferenceEvidence.typeText("SYNTHETIC separate source\n")

        let goals = app.buttons["localCommunicationGoals"].firstMatch
        scrollTo(goals, in: app, upwards: true)
        goals.tap()
        let goal = app.textFields["localCommunicationGoalValue"]
        scrollTo(goal, in: app, upwards: true)
        goal.tap()
        goal.typeText("SYNTHETIC clarify my schedule")
        let evidence = app.textFields["localCommunicationGoalEvidence"]
        scrollTo(evidence, in: app, upwards: true)
        evidence.tap()
        evidence.typeText("SYNTHETIC explicit goal source")
        let save = app.buttons["saveLocalCommunicationGoal"]
        scrollTo(save, in: app, upwards: true)
        save.tap()

        let original = app.staticTexts["SYNTHETIC clarify my schedule"]
        let edit = app.buttons["editLocalCommunicationGoal"]
        scrollTo(edit, in: app, upwards: false)
        XCTAssertTrue(original.exists)
        edit.tap()
        scrollTo(goal, in: app, upwards: true)
        goal.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        goal.typeText(" today")
        let revised = try XCTUnwrap(goal.value as? String)
        XCTAssertTrue(revised.contains("today"))
        scrollTo(save, in: app, upwards: true)
        save.tap()

        let remove = app.buttons["removeLocalCommunicationGoal"]
        scrollTo(remove, in: app, upwards: false)
        XCTAssertFalse(original.exists)
        let changed = app.staticTexts[revised]
        XCTAssertTrue(changed.exists)
        remove.tap()
        let confirm = app.alerts["移除這項溝通目標？"].buttons["移除目標與依據"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertFalse(changed.exists)
        XCTAssertFalse(app.staticTexts["SYNTHETIC explicit goal source"].exists)
        scrollTo(app.staticTexts["SYNTHETIC separate preference"], in: app, upwards: false)
        XCTAssertTrue(app.staticTexts["SYNTHETIC separate source"].exists)
    }

    func testLocalCommunicationGoalSearchFindsEvidenceAndReflectsDeletion() {
        let app = XCUIApplication()
        app.launch()
        let memory = app.buttons["localMemory"].firstMatch
        scrollTo(memory, in: app, upwards: true)
        memory.tap()
        app.buttons["newLocalConversation"].tap()
        app.buttons["enableLocalMemory"].tap()

        let goals = app.buttons["localCommunicationGoals"].firstMatch
        scrollTo(goals, in: app, upwards: true)
        goals.tap()
        let value = app.textFields["localCommunicationGoalValue"]
        let evidence = app.textFields["localCommunicationGoalEvidence"]
        let save = app.buttons["saveLocalCommunicationGoal"]
        for (title, note) in [("SYNTHETIC clarify the plan", "SYNTHETIC routing marker"),
                              ("SYNTHETIC acknowledge the message", "SYNTHETIC separate source")] {
            scrollTo(value, in: app, upwards: true)
            value.tap()
            value.typeText(title)
            scrollTo(evidence, in: app, upwards: true)
            evidence.tap()
            evidence.typeText(note)
            scrollTo(save, in: app, upwards: true)
            save.tap()
        }

        let query = app.textFields["localCommunicationGoalQuery"]
        scrollTo(query, in: app, upwards: false)
        query.tap()
        query.typeText("routing marker\n")
        let matchedField = app.staticTexts["localCommunicationGoalMatchField"].firstMatch
        scrollTo(matchedField, in: app, upwards: true)
        XCTAssertEqual(matchedField.label, "符合目標依據")
        XCTAssertTrue(app.staticTexts["SYNTHETIC clarify the plan"].exists)
        XCTAssertFalse(app.staticTexts["SYNTHETIC acknowledge the message"].exists)

        let preferenceQuery = app.textFields["localMemoryQuery"]
        scrollTo(preferenceQuery, in: app, upwards: false)
        preferenceQuery.tap()
        preferenceQuery.typeText("absent preference\n")
        let clearPreference = app.buttons["clearLocalMemorySearch"]
        scrollTo(clearPreference, in: app, upwards: true)
        clearPreference.tap()
        scrollTo(matchedField, in: app, upwards: true)
        XCTAssertEqual(matchedField.label, "符合目標依據")

        let remove = app.buttons["removeLocalCommunicationGoal"].firstMatch
        scrollTo(remove, in: app, upwards: true)
        remove.tap()
        let confirm = app.alerts["移除這項溝通目標？"].buttons["移除目標與依據"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        let empty = app.staticTexts["localCommunicationGoalNoMatches"]
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["SYNTHETIC clarify the plan"].exists)

        let clear = app.buttons["clearLocalCommunicationGoalSearch"]
        scrollTo(clear, in: app, upwards: false)
        clear.tap()
        scrollTo(app.staticTexts["SYNTHETIC acknowledge the message"], in: app, upwards: true)
        XCTAssertFalse(empty.exists)
    }

    func testLocalSessionKeepsUnconfirmedRepeatedLines() {
        let app = XCUIApplication()
        app.launch()
        let session = app.buttons["localSession"].firstMatch
        scrollTo(session, in: app, upwards: true)
        session.tap()
        let start = app.buttons["startLocalSession"]
        start.tap()

        let input = app.descendants(matching: .any)["sessionInput"].firstMatch
        let add = app.buttons["addSessionSegment"]
        for _ in 0..<2 {
            input.tap()
            input.typeText("SYNTHETIC repeated line")
            add.tap()
        }
        XCTAssertTrue(app.staticTexts["sessionSegment0"].exists)
        XCTAssertTrue(app.staticTexts["sessionSegment1"].exists)

        app.buttons["stopLocalSession"].tap()
        XCTAssertTrue(start.exists)
        XCTAssertFalse(app.staticTexts["sessionSegment0"].exists)
        XCTAssertFalse(app.staticTexts["sessionSegment1"].exists)
    }

    func testSessionAppendDismissesReplyKitKeyboardAndOpensOutcomeReview() {
        let app = XCUIApplication()
        app.launch()
        let memory = app.buttons["localMemory"].firstMatch
        scrollTo(memory, in: app, upwards: true)
        memory.tap()
        app.buttons["newLocalConversation"].tap()
        app.terminate()

        let host = XCUIApplication(bundleIdentifier: "local.communication.synthetic-host")
        _ = activateReplyKitKeyboard(in: host)
        XCTAssertTrue(host.buttons["Reply"].waitForExistence(timeout: 5))

        app.launch()
        let session = app.buttons["localSession"].firstMatch
        scrollTo(session, in: app, upwards: true)
        session.tap()
        let start = app.buttons["startScopedSession"]
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        start.tap()

        let input = app.descendants(matching: .any)["sessionInput"].firstMatch
        input.tap()
        let keyboardReply = app.buttons["Reply"]
        XCTAssertTrue(keyboardReply.waitForExistence(timeout: 5))
        app.buttons["q"].tap()
        XCTAssertEqual(input.value as? String, "q")
        app.buttons["addSessionSegment"].tap()

        XCTAssertTrue(app.staticTexts["sessionSegment0"].exists)
        XCTAssertTrue(keyboardReply.waitForNonExistence(timeout: 3),
                      "A successful manual append should dismiss the active ReplyKit keyboard")

        let review = app.buttons["reviewSessionOutcome"]
        scrollTo(review, in: app, upwards: true)
        review.tap()
        XCTAssertTrue(app.textFields["outcomeGoal"].waitForExistence(timeout: 5))
    }

    func testSessionCorrectionSavesExplicitSenderAndExactQuote() {
        let app = XCUIApplication()
        app.launch()
        let session = app.buttons["localSession"].firstMatch
        scrollTo(session, in: app, upwards: true)
        session.tap()
        app.buttons["startLocalSession"].tap()

        let input = app.descendants(matching: .any)["sessionInput"].firstMatch
        input.tap()
        input.typeText("SYNTHETIC repeat\nSYNTHETIC repeat\nSYNTHETIC follow-up")
        app.buttons["addSessionSegment"].tap()
        let reply = app.buttons.containing(.staticText, identifier: "SYNTHETIC follow-up").firstMatch
        scrollTo(reply, in: app, upwards: true)
        reply.tap()

        let speaker = app.descendants(matching: .any)["sessionCorrectionSpeaker"].firstMatch
        XCTAssertTrue(speaker.waitForExistence(timeout: 5))
        speaker.tap()
        let groupMember = app.buttons["群組成員"]
        let sender = app.textFields["sessionGroupSender"]
        XCTAssertTrue(groupMember.wait(for: \.isHittable, toEqual: true, timeout: 5))
        groupMember.tap()
        if !sender.waitForExistence(timeout: 3), groupMember.isHittable {
            groupMember.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5)).tap()
        }
        XCTAssertTrue(sender.waitForExistence(timeout: 5), "Selecting the group member must reveal its name field")

        let quote = app.descendants(matching: .any)["sessionQuoteTarget"].firstMatch
        XCTAssertTrue(quote.wait(for: \.isHittable, toEqual: true, timeout: 5))
        quote.tap()
        let second = app.buttons["第 2 則｜SYNTHETIC repeat"]
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        second.tap()

        sender.tap()
        sender.typeText("Synthetic member")
        app.buttons["saveSessionCorrection"].tap()

        let senderLabel = app.staticTexts["Synthetic member"]
        scrollTo(senderLabel, in: app, upwards: true)
        XCTAssertTrue(senderLabel.exists)
        XCTAssertTrue(app.staticTexts["引用第 2 則"].exists)
        let stop = app.buttons["stopLocalSession"]
        scrollTo(stop, in: app, upwards: false)
        stop.tap()
        XCTAssertFalse(senderLabel.exists)
    }

    func testSessionImageImportRequiresExplicitAppend() {
        let host = XCUIApplication(bundleIdentifier: "local.communication.synthetic-host")
        host.launchArguments = ["--prepare-import-fixture"]
        host.launch()

        let app = XCUIApplication()
        app.launch()
        let session = app.buttons["localSession"].firstMatch
        scrollTo(session, in: app, upwards: true)
        session.tap()
        app.buttons["startLocalSession"].tap()
        let region = app.descendants(matching: .any)["sessionImageRegion"].firstMatch
        selectSessionPicker("上半部", picker: region, in: app, upwards: false)
        chooseSyntheticSessionImage(in: app)

        let preview = app.descendants(matching: .any)["sessionImagePreview"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 10), "OCR preview must appear")
        let coverage = app.staticTexts["sessionImageCoverage"]
        XCTAssertEqual(coverage.label, "辨識範圍為截圖上半部。下半部未掃描。",
                       "Preview must disclose which side of this screenshot was scanned")
        XCTAssertTrue(app.staticTexts["SYNTHETIC FILE TEST"].exists, "The selected half must retain the upper message")
        XCTAssertFalse(app.staticTexts["SYNTHETIC HIDDEN BOTTOM"].exists)
        XCTAssertFalse(app.staticTexts["sessionSegment0"].exists)
        let append = app.buttons["appendSessionImage"]
        XCTAssertFalse(append.isEnabled, "An unconfirmed screenshot cannot be added")
        let confirmRoom = app.descendants(matching: .any)["confirmSessionImageConversation"].firstMatch
        XCTAssertTrue(confirmRoom.exists, "The room attestation control must be accessible")
        let nativeSwitch = confirmRoom.switches.firstMatch
        let switchControl = nativeSwitch.exists ? nativeSwitch : confirmRoom
        let switchTap = switchControl.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.5))
        switchTap.tap()
        let appendEnabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: append)
        XCTAssertEqual(XCTWaiter.wait(for: [appendEnabled], timeout: 2), .completed,
                       "Attesting to the room must enable append")
        switchTap.tap()
        XCTAssertFalse(append.isEnabled, "Withdrawing confirmation must disable append")
        switchTap.tap()
        append.tap()
        XCTAssertTrue(preview.waitForNonExistence(timeout: 5), "The first preview must close before the next import")
        XCTAssertTrue(app.staticTexts["sessionSegment0"].waitForExistence(timeout: 5), "Append must create segment zero")
        XCTAssertTrue(app.staticTexts["SYNTHETIC FILE TEST"].exists)
        XCTAssertFalse(app.staticTexts["SYNTHETIC HIDDEN BOTTOM"].exists)
        XCTAssertTrue(app.staticTexts["未指定說話者 · 文字未確認"].exists,
                      "Room attestation must leave speaker and OCR text unconfirmed")

        selectSessionPicker("下半部", picker: region, in: app, upwards: false)
        chooseSyntheticSessionImage(in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 10), "OCR preview must reappear on a new import")
        XCTAssertEqual(coverage.label, "辨識範圍為截圖下半部。上半部未掃描。",
                       "A new import must report its own region, including which half was omitted")
        XCTAssertTrue(app.staticTexts["SYNTHETIC HIDDEN BOTTOM"].exists)
        XCTAssertFalse(append.isEnabled, "A new screenshot ticket requires its own confirmation")
        app.buttons["cancelSessionImage"].tap()
        XCTAssertTrue(app.staticTexts["sessionSegment0"].exists)
        XCTAssertFalse(app.staticTexts["sessionSegment1"].exists)
    }

    func testImportedScreenshotReturnsForExplicitConversationConfirmation() {
        let host = XCUIApplication(bundleIdentifier: "local.communication.synthetic-host")
        host.launchArguments = ["--prepare-import-fixture"]
        host.launch()

        let app = XCUIApplication()
        app.launch()
        stageContext(in: app)
        let editor = app.textViews["contextInput"]
        scrollTo(editor, in: app, upwards: false)
        editor.tap()
        editor.typeText("Pending test draft")
        let session = app.buttons["localSession"].firstMatch
        scrollTo(session, in: app, upwards: false)
        session.tap()
        app.buttons["startLocalSession"].tap()

        let region = app.descendants(matching: .any)["sessionImageRegion"].firstMatch
        scrollTo(region, in: app, upwards: false)
        region.tap()
        app.buttons["上半部"].firstMatch.tap()
        chooseSyntheticSessionImage(in: app)

        let preview = app.descendants(matching: .any)["sessionImagePreview"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 10))
        let confirmRoom = app.descendants(matching: .any)["confirmSessionImageConversation"].firstMatch
        let nativeSwitch = confirmRoom.switches.firstMatch
        let switchControl = nativeSwitch.exists ? nativeSwitch : confirmRoom
        switchControl.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.5)).tap()
        let append = app.buttons["appendSessionImage"]
        XCTAssertTrue(append.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        append.tap()
        XCTAssertTrue(app.staticTexts["sessionSegment0"].waitForExistence(timeout: 5))

        let use = app.buttons["useSessionSegmentForReply"].firstMatch
        XCTAssertTrue(use.waitForExistence(timeout: 5), "An imported conversation should have a next step for replies")
        scrollTo(use, in: app, upwards: true)
        use.tap()
        let replacement = app.alerts["取代目前草稿？"]
        XCTAssertTrue(replacement.waitForExistence(timeout: 5))
        replacement.buttons["取消"].tap()
        XCTAssertTrue(app.staticTexts["sessionSegment0"].exists)
        use.tap()
        replacement.buttons["取代草稿"].tap()
        let input = app.textViews["contextInput"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, "SYNTHETIC FILE TEST")
        XCTAssertEqual(app.staticTexts["contextStatus"].label, "請核對文字後再確認。")
        XCTAssertFalse(app.buttons["suggestionReply"].isEnabled)
        XCTAssertFalse(app.staticTexts["workspaceContextExcerpt"].exists)
        XCTAssertFalse(app.buttons["revokeContext"].exists)

        let stage = app.buttons["stageContext"]
        XCTAssertTrue(stage.isEnabled)
        stage.tap()
        XCTAssertTrue(app.staticTexts["workspaceKeyboardNextStep"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["workspaceContextExcerpt"].label.contains("SYNTHETIC FILE TEST"))
        XCTAssertTrue(app.buttons["suggestionReply"].isEnabled)
    }

    func testSessionCustomRectangleDisclosesBoundsAndExcludesOutsideText() {
        let host = XCUIApplication(bundleIdentifier: "local.communication.synthetic-host")
        host.launchArguments = ["--prepare-import-fixture"]
        host.launch()

        let app = XCUIApplication()
        app.launch()
        let session = app.buttons["localSession"].firstMatch
        scrollTo(session, in: app, upwards: true)
        session.tap()
        app.buttons["startLocalSession"].tap()

        let region = app.descendants(matching: .any)["sessionImageRegion"].firstMatch
        selectSessionPicker("自訂矩形", picker: region, in: app, upwards: false)

        for (edge, adjustment, taps) in [
            ("Left", "Increment", 1), ("Top", "Increment", 1),
            ("Right", "Decrement", 1), ("Bottom", "Decrement", 32)
        ] {
            let control = app.buttons["sessionImageCrop" + edge + "-" + adjustment]
            scrollTo(control, in: app, upwards: true)
            for _ in 0..<taps { control.tap() }
        }

        scrollTo(app.buttons["chooseSessionImage"], in: app, upwards: true)
        chooseSyntheticSessionImage(in: app)
        let preview = app.descendants(matching: .any)["sessionImagePreview"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["sessionImageCoverage"].label,
                       "辨識範圍為截圖從左 1% 至 99%、從上 1% 至 68%。其餘範圍未掃描。")
        let recognizedLines = app.staticTexts.matching(
            NSPredicate(format: "label IN %@", ["已確認文字", "文字未確認", "辨識可能有誤"])
        )
        XCTAssertEqual(recognizedLines.count, 1)
        let inside = app.staticTexts["SYNTHETIC FILE TEST"]
        let outside = app.staticTexts["SYNTHETIC HIDDEN BOTTOM"]
        XCTAssertTrue(inside.exists)
        XCTAssertFalse(outside.exists)
        XCTAssertFalse(app.staticTexts["sessionSegment0"].exists)

        let append = app.buttons["appendSessionImage"]
        XCTAssertFalse(append.isEnabled)
        let confirmation = app.descendants(matching: .any)["confirmSessionImageConversation"].firstMatch
        let nativeSwitch = confirmation.switches.firstMatch
        let switchControl = nativeSwitch.exists ? nativeSwitch : confirmation
        switchControl.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.5)).tap()
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: append)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 2), .completed)
        append.tap()

        XCTAssertTrue(app.staticTexts["sessionSegment0"].waitForExistence(timeout: 5))
        XCTAssertTrue(inside.exists)
        XCTAssertFalse(outside.exists)
    }

    func testSessionImageStitchesOnlyConfirmedMatchingBoundary() {
        let host = XCUIApplication(bundleIdentifier: "local.communication.synthetic-host")
        host.launchArguments = ["--prepare-import-fixture", "--separated-import-blocks"]
        host.launch()

        let app = XCUIApplication()
        app.launch()
        let session = app.buttons["localSession"].firstMatch
        scrollTo(session, in: app, upwards: true)
        session.tap()
        app.buttons["startLocalSession"].tap()

        let input = app.descendants(matching: .any)["sessionInput"].firstMatch
        input.tap()
        input.typeText("SYNTHETIC EARLIER\nSYNTHETIC FILE TEST")
        app.buttons["addSessionSegment"].tap()
        let firstSegment = app.staticTexts["sessionSegment0"]
        XCTAssertTrue(firstSegment.waitForExistence(timeout: 5))
        chooseSyntheticSessionImage(in: app)

        let preview = app.descendants(matching: .any)["sessionImagePreview"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["sessionImageContinuity"].label, "有 1 處訊息可能不連續。")
        let append = app.buttons["appendSessionImage"]
        XCTAssertEqual(append.label, "另存一段")
        XCTAssertFalse(append.isEnabled)
        let confirmRoom = app.descendants(matching: .any)["confirmSessionImageConversation"].firstMatch
        let nativeSwitch = confirmRoom.switches.firstMatch
        let switchControl = nativeSwitch.exists ? nativeSwitch : confirmRoom
        let switchTap = switchControl.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.5))
        switchTap.tap()

        let mode = app.descendants(matching: .any)["sessionImageOverlapMode"].firstMatch
        XCTAssertTrue(mode.waitForExistence(timeout: 5), "Preview must offer a choice to verify the overlapping lines")
        selectSessionPicker("接在前面", picker: mode, in: app, upwards: true)
        let stored = app.descendants(matching: .any)["sessionImageOverlapStored0"].firstMatch
        let captured = app.descendants(matching: .any)["sessionImageOverlapCaptured0"].firstMatch
        scrollTo(captured, in: app, upwards: true)
        XCTAssertEqual(stored.label, "上一段 · 第 1 則 · 未指定說話者，SYNTHETIC EARLIER")
        XCTAssertEqual(captured.label, "這張截圖 · 第 2 則 · 未指定說話者，SYNTHETIC HIDDEN BOTTOM")
        XCTAssertEqual(append.label, "確認重疊並加入")
        append.tap()

        let mismatch = app.staticTexts["sessionImageOverlapMismatch"]
        scrollTo(mismatch, in: app, upwards: true)
        XCTAssertTrue(preview.exists, "A rejected boundary must keep the screenshot available for correction")
        selectSessionPicker("接在後面", picker: mode, in: app, upwards: false)
        scrollTo(captured, in: app, upwards: true)
        XCTAssertEqual(stored.label, "上一段 · 第 2 則 · 未指定說話者，SYNTHETIC FILE TEST")
        XCTAssertEqual(captured.label, "這張截圖 · 第 1 則 · 未指定說話者，SYNTHETIC FILE TEST")
        XCTAssertFalse(mismatch.exists)

        scrollTo(switchControl, in: app, upwards: false)
        switchTap.tap()
        XCTAssertFalse(append.isEnabled, "Choosing a boundary cannot replace room attestation")
        switchTap.tap()
        XCTAssertTrue(append.wait(for: \.isEnabled, toEqual: true, timeout: 2))
        append.tap()

        XCTAssertTrue(preview.waitForNonExistence(timeout: 5))
        let newLine = app.staticTexts["SYNTHETIC HIDDEN BOTTOM"]
        scrollTo(newLine, in: app, upwards: true)
        XCTAssertEqual(app.staticTexts["sessionSegmentContinuity"].label, "有 1 處訊息可能不連續。")
        XCTAssertTrue(firstSegment.exists)
        XCTAssertTrue(app.staticTexts["SYNTHETIC EARLIER"].exists)
        XCTAssertEqual(app.staticTexts.matching(identifier: "SYNTHETIC FILE TEST").count, 1)
        XCTAssertFalse(app.staticTexts["sessionSegment1"].exists)
    }

    private func selectSessionPicker(_ title: String, picker: XCUIElement, in app: XCUIApplication, upwards: Bool) {
        let option = app.buttons[title].firstMatch
        let selected = NSPredicate { _, _ in picker.value as? String == title }
        for _ in 0..<2 {
            if !option.exists {
                scrollTo(picker, in: app, upwards: upwards)
                picker.tap()
            }
            XCTAssertTrue(option.wait(for: \.isHittable, toEqual: true, timeout: 5))
            option.tap()
            let changed = XCTNSPredicateExpectation(predicate: selected, object: picker)
            if XCTWaiter.wait(for: [changed], timeout: 2) == .completed { return }
        }
        XCTAssertEqual(picker.value as? String, title, "The picker must commit the requested selection")
    }

    private func chooseSyntheticSessionImage(in app: XCUIApplication, using identifier: String = "chooseSessionImage") {
        let choose = app.buttons[identifier]
        scrollTo(choose, in: app, upwards: false)
        XCTAssertTrue(choose.isEnabled)
        tapVisible(choose, in: app)
        let fixture = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "ReplyKit-Synthetic-Context")).firstMatch
        if !fixture.waitForExistence(timeout: 2) {
            let browse = app.buttons["Browse"].firstMatch
            if browse.waitForExistence(timeout: 24) { browse.tap() }
            let onDevice = app.descendants(matching: .any)["On My iPhone"].firstMatch
            if onDevice.waitForExistence(timeout: 12) { onDevice.tap() }
            let folder = app.descendants(matching: .any)["Synthetic Chat"].firstMatch
            if folder.waitForExistence(timeout: 12) { folder.tap() }
        }
        XCTAssertTrue(fixture.waitForExistence(timeout: 8))
        let menu = app.buttons["OverflowBarButtonItem"].firstMatch
        if menu.waitForExistence(timeout: 4) {
            menu.tap()
            let list = app.buttons["List"].firstMatch
            if list.waitForExistence(timeout: 4) {
                list.tap()
            } else {
                let debug = XCTAttachment(string: app.debugDescription)
                debug.lifetime = .keepAlways
                add(debug)
                menu.tap()
            }
        }
        fixture.tap()
        if !fixture.waitForNonExistence(timeout: 2) {
            fixture.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.4)).tap()
        }
        XCTAssertTrue(fixture.waitForNonExistence(timeout: 5), "Files must dismiss after selecting the synthetic image")
    }

    func testLocalMemoryResetRequiresConfirmationAndErasesTheStore() {
        let app = XCUIApplication()
        app.launch()

        let memory = app.buttons["localMemory"].firstMatch
        scrollTo(memory, in: app, upwards: true)
        memory.tap()
        app.buttons["newLocalConversation"].tap()
        let selectedID = app.staticTexts.containing(NSPredicate(format: "label MATCHES %@", "[0-9A-F-]{36}")).firstMatch
        XCTAssertTrue(selectedID.exists)
        let originalID = selectedID.label
        app.buttons["enableLocalMemory"].tap()

        let value = app.textFields["preferenceValue"]
        scrollTo(value, in: app, upwards: true)
        value.tap()
        value.typeText("SYNTHETIC reset preference")
        let evidence = app.textFields["preferenceEvidence"]
        evidence.tap()
        evidence.typeText("SYNTHETIC reset evidence")
        let save = app.buttons["savePreference"]
        scrollTo(save, in: app, upwards: true)
        save.tap()
        let saved = app.staticTexts["SYNTHETIC reset preference"]
        scrollTo(saved, in: app, upwards: true)

        let reset = app.buttons["resetLocalMemory"]
        scrollTo(reset, in: app, upwards: true)
        reset.tap()
        let confirmation = app.alerts["刪除所有本機記憶？"]
        XCTAssertTrue(confirmation.exists)
        confirmation.buttons["取消"].tap()
        XCTAssertTrue(saved.exists)

        reset.tap()
        confirmation.buttons["刪除所有記憶"].tap()
        XCTAssertFalse(selectedID.exists)
        XCTAssertFalse(value.exists)
        XCTAssertFalse(saved.exists)

        scrollTo(reset, in: app, upwards: true)
        reset.tap()
        confirmation.buttons["刪除所有記憶"].tap()
        XCTAssertFalse(app.staticTexts["localMemoryResetFailed"].exists)

        let requested = app.textFields["requestedConversationID"]
        scrollTo(requested, in: app, upwards: false)
        requested.tap()
        requested.typeText(originalID)
        app.buttons["openLocalConversation"].tap()
        XCTAssertTrue(app.staticTexts["localMemoryDisabled"].exists)
        let enable = app.buttons["enableLocalMemory"]
        scrollTo(enable, in: app, upwards: true)
        tapVisible(enable, in: app)
        scrollTo(value, in: app, upwards: true)
        XCTAssertFalse(saved.exists)
        XCTAssertFalse(app.staticTexts["SYNTHETIC reset evidence"].exists)
    }

    func testOutcomeReviewUsesExplicitlySelectedSavedGoalWithoutInferringASend() {
        let app = XCUIApplication()
        app.launch()
        let goalText = "SYNTHETIC confirm practice time"
        let evidenceText = "SYNTHETIC declaration for this goal"

        let memory = app.buttons["localMemory"].firstMatch
        scrollTo(memory, in: app, upwards: true)
        memory.tap()
        app.buttons["newLocalConversation"].tap()
        app.buttons["enableLocalMemory"].tap()
        let goals = app.buttons["localCommunicationGoals"].firstMatch
        scrollTo(goals, in: app, upwards: true)
        goals.tap()
        let goal = app.textFields["localCommunicationGoalValue"]
        scrollTo(goal, in: app, upwards: true)
        goal.tap()
        goal.typeText(goalText)
        let evidence = app.textFields["localCommunicationGoalEvidence"]
        scrollTo(evidence, in: app, upwards: true)
        evidence.tap()
        evidence.typeText(evidenceText)
        let save = app.buttons["saveLocalCommunicationGoal"]
        scrollTo(save, in: app, upwards: true)
        save.tap()
        XCTAssertTrue(app.staticTexts[goalText].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()

        let session = app.buttons["localSession"].firstMatch
        scrollTo(session, in: app, upwards: true)
        session.tap()
        let start = app.buttons["startScopedSession"]
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        start.tap()
        let input = app.descendants(matching: .any)["sessionInput"].firstMatch
        input.tap()
        input.typeText("SYNTHETIC selected line")
        app.buttons["addSessionSegment"].tap()

        let review = app.buttons["reviewSessionOutcome"]
        scrollTo(review, in: app, upwards: true)
        review.tap()
        let evaluate = app.buttons["evaluateOutcome"]
        XCTAssertTrue(evaluate.waitForExistence(timeout: 5))
        XCTAssertFalse(evaluate.isEnabled)
        XCTAssertFalse(app.staticTexts[goalText].exists)

        let choose = app.buttons["chooseSavedOutcomeGoal"]
        XCTAssertTrue(choose.waitForExistence(timeout: 5), "Saved goals should be available only after opening the chooser.")
        choose.tap()
        let option = app.buttons.matching(identifier: "selectSavedOutcomeGoal").firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 5))
        XCTAssertEqual(option.label, goalText)
        XCTAssertFalse(app.staticTexts[evidenceText].exists)
        option.tap()
        XCTAssertEqual(app.staticTexts["selectedSavedOutcomeGoal"].label, goalText)

        scrollTo(evaluate, in: app, upwards: true)
        evaluate.tap()
        XCTAssertTrue(app.staticTexts["outcomeUnknown"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["confirmGoalAchieved"].exists)
    }

    func testOutcomeReviewLeavesUnverifiedSendUnknown() {
        let app = XCUIApplication()
        app.launch()

        let memory = app.buttons["localMemory"].firstMatch
        scrollTo(memory, in: app, upwards: true)
        memory.tap()
        app.buttons["newLocalConversation"].tap()
        app.navigationBars.buttons.firstMatch.tap()

        let session = app.buttons["localSession"].firstMatch
        scrollTo(session, in: app, upwards: true)
        session.tap()
        let start = app.buttons["startScopedSession"]
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        start.tap()
        let input = app.descendants(matching: .any)["sessionInput"].firstMatch
        input.tap()
        input.typeText("SYNTHETIC selected line")
        app.buttons["addSessionSegment"].tap()

        let review = app.buttons["reviewSessionOutcome"]
        scrollTo(review, in: app, upwards: true)
        review.tap()
        let goal = app.textFields["outcomeGoal"]
        XCTAssertTrue(goal.waitForExistence(timeout: 5))
        goal.tap()
        goal.typeText("SYNTHETIC confirm practice time")

        let evaluate = app.buttons["evaluateOutcome"]
        scrollTo(evaluate, in: app, upwards: true)
        evaluate.tap()
        let unknown = app.staticTexts["outcomeUnknown"]
        scrollTo(unknown, in: app, upwards: true)
        XCTAssertTrue(unknown.exists)
        XCTAssertFalse(app.buttons["confirmGoalAchieved"].exists)
    }

    func testOfflineReplyRequiresExplicitCopyAndRevocationStopsAssistance() {
        let app = XCUIApplication()
        app.launch()

        stageContext(in: app)

        let reply = app.buttons["suggestionReply"]
        scrollTo(reply, in: app, upwards: true)
        XCTAssertTrue(reply.isEnabled)
        reply.tap()

        let primary = app.buttons["primaryReply"]
        scrollTo(primary, in: app, upwards: true)
        XCTAssertTrue(primary.isEnabled)
        XCTAssertTrue(primary.label.contains("先回覆收到") || primary.staticTexts["先回覆收到"].exists)
        XCTAssertTrue(primary.label.contains("先簡短回覆，細節可以留到下一則訊息。")
                      || primary.staticTexts["先簡短回覆，細節可以留到下一則訊息。"].exists)
        let alternate = app.buttons["alternateReply"]
        scrollTo(alternate, in: app, upwards: true)
        XCTAssertTrue(alternate.isEnabled)
        XCTAssertTrue(alternate.label.contains("釐清下一步") || alternate.staticTexts["釐清下一步"].exists)
        XCTAssertTrue(alternate.label.contains("把需要確認的事問清楚，但會多一輪對話。")
                      || alternate.staticTexts["把需要確認的事問清楚，但會多一輪對話。"].exists)

        let copy = app.buttons["copySuggestion"]
        scrollTo(copy, in: app, upwards: true)
        XCTAssertFalse(copy.isEnabled)

        scrollTo(alternate, in: app, upwards: false)
        alternate.tap()
        scrollTo(copy, in: app, upwards: true)
        XCTAssertTrue(copy.isEnabled)

        scrollTo(primary, in: app, upwards: false)
        primary.tap()
        scrollTo(copy, in: app, upwards: true)
        XCTAssertTrue(copy.isEnabled)
        copy.tap()
        let timing = app.staticTexts["localReplyDuration"]
        scrollTo(timing, in: app, upwards: true)
        XCTAssertTrue(timing.label.hasPrefix("本機建議耗時 "))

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
        let revoke = app.buttons["revokeContext"]
        app.swipeDown()
        scrollTo(revoke, in: app, upwards: false)
        tapVisible(revoke, in: app)
        XCTAssertEqual(app.staticTexts["contextStatus"].label, "已撤銷這段對話。")

        scrollTo(reply, in: app, upwards: true)
        XCTAssertFalse(reply.isEnabled)
        XCTAssertFalse(copy.exists)
    }

    func testThirdPartyKeyboardPreviewsButOnlyTypesUserKeys() {
        let app = XCUIApplication()
        app.launch()
        stageContext(in: app)

        let host = XCUIApplication(bundleIdentifier: "local.communication.synthetic-host")
        let composer = activateReplyKitKeyboard(in: host)
        let reply = host.buttons["Reply"]

        XCTAssertTrue(reply.waitForExistence(timeout: 5))
        XCTAssertTrue(reply.isEnabled)
        XCTAssertTrue(host.staticTexts["keyboardContextExcerpt"].label.contains("SYNTHETIC: 3 PM?"))
        reply.tap()
        let preview = host.staticTexts.containing(
            NSPredicate(format: "label CONTAINS %@", "Let me check and get back to you.")
        ).firstMatch
        XCTAssertTrue(preview.exists)
        XCTAssertTrue(host.staticTexts["keyboardReplyAlternate"].exists)
        XCTAssertEqual(composer.value as? String, "Synthetic composer")
        let details = host.buttons["keyboardReplyPrimaryDetails"]
        let tradeoff = host.staticTexts["keyboardReplyPrimaryTradeoff"]
        XCTAssertFalse(tradeoff.exists)
        details.tap()
        XCTAssertTrue(tradeoff.exists)
        XCTAssertEqual(composer.value as? String, "Synthetic composer")
        details.tap()
        XCTAssertFalse(tradeoff.exists)
        host.buttons["Agent"].tap()
        let toneCheck = host.buttons["keyboardAgentTone"]
        XCTAssertTrue(toneCheck.exists)
        XCTAssertFalse(preview.exists)
        toneCheck.tap()
        XCTAssertTrue(host.staticTexts["keyboardAgentAdvice"].exists)
        XCTAssertTrue(host.staticTexts["keyboardAgentReason"].exists)
        XCTAssertTrue(host.staticTexts["keyboardAgentTradeoff"].exists)
        XCTAssertEqual(composer.value as? String, "Synthetic composer")
        reply.tap()
        XCTAssertTrue(preview.exists)
        let cancel = host.buttons["Cancel"]
        cancel.tap()
        XCTAssertFalse(cancel.exists)
        XCTAssertFalse(preview.exists)
        XCTAssertEqual(composer.value as? String, "Synthetic composer")

        reply.tap()
        let choice = host.buttons["keyboardSelectAlternate"]
        if !choice.isHittable { host.swipeUp() }
        choice.tap()
        let handoff = host.staticTexts["keyboardHandoffHint"]
        XCTAssertTrue(handoff.label.contains("釐清下一步"))
        XCTAssertEqual(composer.value as? String, "Synthetic composer")

        app.activate()
        let shortcut = app.buttons["workspaceReplyHandoff"]
        scrollTo(shortcut, in: app, upwards: false)
        shortcut.tap()
        let alternate = app.buttons["alternateReply"]
        scrollTo(alternate, in: app, upwards: true)
        XCTAssertTrue(alternate.label.contains("Is there anything you need me to confirm?"))
        alternate.tap()
        let copy = app.buttons["copySuggestion"]
        scrollTo(copy, in: app, upwards: true)
        copy.tap()
        XCTAssertTrue(app.staticTexts["suggestionCopied"].exists)

        host.activate()
        composer.tap()
        paste(in: host, composer: composer)
        XCTAssertEqual(composer.value as? String, "Is there anything you need me to confirm?")

        app.activate()
        let revoke = app.buttons["revokeContext"]
        scrollTo(shortcut, in: app, upwards: false)
        scrollTo(revoke, in: app, upwards: true)
        tapVisible(revoke, in: app)
        XCTAssertEqual(app.staticTexts["contextStatus"].label, "已撤銷這段對話。")

        host.terminate()
        host.launch()
        composer.tap()
        XCTAssertTrue(reply.waitForExistence(timeout: 5))
        XCTAssertFalse(reply.isEnabled)
        XCTAssertEqual(host.staticTexts["keyboardContextStatus"].label, "貼上聊天文字即可開始")
        XCTAssertFalse(host.staticTexts["keyboardContextExcerpt"].exists)
        host.buttons["Agent"].tap()
        XCTAssertFalse(host.buttons["keyboardAgentTone"].isEnabled)
        XCTAssertFalse(host.staticTexts["keyboardAgentAdvice"].exists)
        host.buttons["Cancel"].tap()
        host.buttons["q"].tap()
        XCTAssertEqual(composer.value as? String, "q")
    }

    func testThirdPartyKeyboardCopiesSelectedReplyWithExplicitTap() {
        let app = XCUIApplication()
        app.launch()
        stageContext(in: app)

        let host = XCUIApplication(bundleIdentifier: "local.communication.synthetic-host")
        let composer = activateReplyKitKeyboard(in: host)
        let reply = host.buttons["Reply"]
        XCTAssertTrue(reply.waitForExistence(timeout: 5))
        reply.tap()
        let copy = host.buttons["keyboardCopySelectedReply"]
        XCTAssertFalse(copy.exists)
        let choice = host.buttons["keyboardSelectAlternate"]
        if !choice.isHittable { host.swipeUp() }
        choice.tap()
        XCTAssertEqual(composer.value as? String, "Synthetic composer")

        XCTAssertTrue(copy.waitForExistence(timeout: 5), "The selected reply should offer an explicit copy action")
        copy.tap()
        XCTAssertEqual(composer.value as? String, "Synthetic composer")
        XCTAssertTrue(host.staticTexts["keyboardHandoffHint"].label.contains("已複製"))

        paste(in: host, composer: composer)
        XCTAssertEqual(composer.value as? String, "Is there anything you need me to confirm?")
        XCTAssertTrue(copy.waitForNonExistence(timeout: 5), "A draft change must dismiss the previous copy action")
    }

    func testThirdPartyKeyboardImportsConversationAndCopiesOfflineReply() {
        let app = XCUIApplication()
        app.launch()
        app.terminate()

        let host = XCUIApplication(bundleIdentifier: "local.communication.synthetic-host")
        host.launchArguments = ["--prepare-keyboard-paste-fixture"]
        let composer = activateReplyKitKeyboard(in: host)
        let reply = host.buttons["Reply"]
        let excerpt = host.staticTexts["keyboardPastedConversation"]
        let contextStatus = host.staticTexts["keyboardContextExcerpt"]
        let initialContext = contextStatus.exists ? contextStatus.label : nil
        XCTAssertFalse(excerpt.exists)

        let pasteConversation = host.buttons["keyboardPasteConversation"]
        XCTAssertTrue(pasteConversation.exists, "The keyboard must expose a system paste control")
        host.buttons["copyConversationFixture"].tap()
        composer.tap()
        XCTAssertFalse(excerpt.exists)
        XCTAssertEqual(contextStatus.exists ? contextStatus.label : nil, initialContext,
                       "Copying in the chat app must not import anything")
        XCTAssertTrue(pasteConversation.isEnabled)
        pasteConversation.tap()

        XCTAssertTrue(excerpt.waitForExistence(timeout: 5))
        XCTAssertEqual(excerpt.label, "明天下午三點方便嗎？")
        XCTAssertEqual(composer.value as? String, "Synthetic composer")
        XCTAssertTrue(reply.isEnabled)

        reply.tap()
        XCTAssertFalse(host.buttons["keyboardModelReplies"].exists)
        XCTAssertEqual(host.staticTexts["keyboardReplyPrimary"].label, "我先確認一下，再回覆你。")
        host.buttons["keyboardSelectPrimary"].tap()
        host.buttons["keyboardCopySelectedReply"].tap()
        XCTAssertEqual(composer.value as? String, "Synthetic composer")
        XCTAssertTrue(host.staticTexts["keyboardHandoffHint"].label.contains("已複製"))

        paste(in: host, composer: composer)
        XCTAssertEqual(composer.value as? String, "我先確認一下，再回覆你。")
        host.textFields["otherSyntheticComposer"].tap()
        switchToReplyKitKeyboard(in: host)
        XCTAssertFalse(excerpt.exists)
        let nextContext = contextStatus.exists ? contextStatus.label : nil
        XCTAssertTrue(nextContext == nil || nextContext == initialContext,
                      "The pasted conversation must never follow the keyboard to another document")
        if nextContext == nil {
            XCTAssertTrue(reply.wait(for: \.isEnabled, toEqual: false, timeout: 5))
        }
    }

    func testInvalidKeyboardPasteDoesNotReuseEarlierAppContext() {
        let app = XCUIApplication()
        app.launch()
        stageContext(in: app)

        let host = XCUIApplication(bundleIdentifier: "local.communication.synthetic-host")
        host.launchArguments = ["--prepare-keyboard-paste-fixture"]
        let composer = activateReplyKitKeyboard(in: host)
        let reply = host.buttons["Reply"]
        XCTAssertTrue(reply.isEnabled)

        host.buttons["copyBlankConversationFixture"].tap()
        composer.tap()
        host.buttons["keyboardPasteConversation"].tap()

        let status = host.staticTexts["keyboardContextStatus"]
        let invalid = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@", "沒有可用的聊天文字"),
            object: status
        )
        XCTAssertEqual(XCTWaiter.wait(for: [invalid], timeout: 5), .completed)
        let disabled = reply.wait(for: \.isEnabled, toEqual: false, timeout: 5)
        if !disabled, reply.isHittable { reply.tap() }
        XCTAssertFalse(host.staticTexts["keyboardReplyPrimary"].exists)
        XCTAssertTrue(disabled)
        XCTAssertFalse(host.staticTexts["keyboardContextExcerpt"].exists)
    }

    private func activateReplyKitKeyboard(in host: XCUIApplication) -> XCUIElement {
        addTeardownBlock { @MainActor in
            let settings = self.installedKeyboards()
            let installed = settings.staticTexts["ReplyKit"].firstMatch
            if installed.exists {
                installed.swipeLeft()
                let delete = settings.buttons["Delete"].firstMatch
                XCTAssertTrue(delete.waitForExistence(timeout: 5))
                delete.tap()
                XCTAssertTrue(installed.waitForNonExistence(timeout: 5))
            }
            host.activate()
            let composer = host.textFields["syntheticComposer"]
            XCTAssertTrue(composer.waitForExistence(timeout: 5))
            composer.tap()
            XCTAssertTrue(host.keys["q"].firstMatch.waitForExistence(timeout: 5))
            XCTAssertFalse(host.buttons["Reply"].exists)
        }
        let settings = installedKeyboards()
        let installed = settings.staticTexts["ReplyKit"].firstMatch
        if !installed.exists {
            settings.descendants(matching: .any)
                .matching(NSPredicate(format: "label BEGINSWITH %@", "Add New Keyboard"))
                .firstMatch.tap()
            let keyboard = settings.staticTexts["ReplyKit"].firstMatch
            scrollTo(keyboard, in: settings, upwards: true)
            keyboard.tap()
            XCTAssertTrue(installed.waitForExistence(timeout: 5))
        }

        host.launch()
        let composer = host.textFields["syntheticComposer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap()
        switchToReplyKitKeyboard(in: host)
        return composer
    }

    private func switchToReplyKitKeyboard(in host: XCUIApplication) {
        if !host.buttons["Reply"].exists {
            let globe = host.buttons.matching(NSPredicate(format: "label IN %@", ["Next keyboard", "Switch Keyboard", "Switch keyboard"])).firstMatch
            XCTAssertTrue(globe.waitForExistence(timeout: 5))
            globe.press(forDuration: 1)
            host.descendants(matching: .any)["ReplyKit"].firstMatch.tap()
        }
        XCTAssertTrue(host.buttons["Reply"].waitForExistence(timeout: 5))
    }

    private func installedKeyboards() -> XCUIApplication {
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.terminate()
        settings.launch()
        for label in ["General", "Keyboard"] {
            let row = settings.staticTexts[label].firstMatch
            scrollTo(row, in: settings, upwards: true)
            row.tap()
        }
        settings.buttons["KEYBOARDS"].firstMatch.tap()
        return settings
    }

    private func paste(in host: XCUIApplication, composer: XCUIElement) {
        composer.press(forDuration: 1)
        let menuPaste = host.menuItems["Paste"].firstMatch
        if menuPaste.waitForExistence(timeout: 2) {
            menuPaste.tap()
        } else {
            host.buttons["Paste"].firstMatch.tap()
        }
        let allowPaste = host.buttons["Allow Paste"].firstMatch
        if allowPaste.waitForExistence(timeout: 2) { allowPaste.tap() }
    }

    private func openScreenshotAction(in host: XCUIApplication) {
        let share = host.buttons["shareChatScreenshot"]
        XCTAssertTrue(share.waitForExistence(timeout: 10))
        share.tap()
        let actionName = "ReplyKit 截圖助理"
        let action = host.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", actionName)
        ).firstMatch
        for _ in 0..<5 {
            if action.isHittable { break }
            host.swipeUp()
        }
        if !action.exists && host.buttons["editButton"].exists {
            host.buttons["editButton"].tap()
            let row = host.cells.containing(.staticText, identifier: actionName).firstMatch
            if row.waitForExistence(timeout: 4), row.switches.firstMatch.value as? String == "0" {
                row.switches.firstMatch.tap()
            }
            host.buttons["Done"].tap()
        }
        XCTAssertTrue(action.waitForExistence(timeout: 5), "ReplyKit screenshot action is unavailable in the system share sheet.")
        action.tap()
    }

    private func chooseScreenshotSection(_ number: Int, in host: XCUIApplication, picker: XCUIElement,
                                         expectedLabel: String? = nil) {
        picker.tap()
        let item = host.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "片段 \(number) ·")).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        if let expectedLabel {
            XCTAssertEqual(item.label, expectedLabel)
        }
        item.tap()
    }

    private func turnOn(_ toggle: XCUIElement) {
        if toggle.value as? String != "1" { toggle.tap() }
        if toggle.value as? String != "1" {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)).tap()
        }
        XCTAssertEqual(toggle.value as? String, "1")
    }

    private func stageContext(in app: XCUIApplication) {
        let input = app.textViews["contextInput"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        input.typeText("SYNTHETIC: 3 PM?")
        let stage = app.buttons["stageContext"]
        scrollTo(stage, in: app, upwards: true)
        stage.tap()
        XCTAssertEqual(app.staticTexts["contextStatus"].label, "對話已就緒，最多保留 5 分鐘。")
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

    private func finishEditing(using identifier: String, in app: XCUIApplication) {
        let finish = app.buttons[identifier]
        XCTAssertTrue(finish.wait(for: \.isHittable, toEqual: true, timeout: 5))
        finish.tap()
        XCTAssertTrue(app.keyboards.firstMatch.wait(for: \.exists, toEqual: false, timeout: 5))
    }

    private func tapVisible(_ element: XCUIElement, in app: XCUIApplication) {
        let window = app.frame
        let navigationBar = app.navigationBars.firstMatch
        let tabBar = app.tabBars.firstMatch
        let top = navigationBar.exists ? max(window.minY, navigationBar.frame.maxY) : window.minY
        let bottom = tabBar.exists ? min(window.maxY, tabBar.frame.minY) : window.maxY
        let viewport = CGRect(x: window.minX, y: top, width: window.width, height: bottom - top)
        for _ in 0..<3 {
            let visible = element.frame.intersection(viewport)
            if visible.height >= 24 {
                app.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: visible.midX - window.minX, dy: visible.midY - window.minY))
                    .tap()
                return
            }
            let forward = element.frame.midY > viewport.midY
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: forward ? 0.68 : 0.42))
            let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: forward ? 0.42 : 0.68))
            from.press(forDuration: 0.05, thenDragTo: to)
        }
        XCTFail("The control is not visible above the tab bar")
    }
}
