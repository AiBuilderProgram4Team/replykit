import XCTest
@testable import SpikeCore

final class ManagedScreenshotReplyTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 1_000)
    private let token = String(repeating: "A", count: 43)

    func testExpiredImageProvisionRemembersManagedChoiceWithoutKeepingToken() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preferenceDirectory = directory.appending(path: "Application Support")
        XCTAssertFalse(ManagedScreenshotSession.remembersManagedPath(in: preferenceDirectory))
        let file = directory.appending(path: "replykit-managed-test.json")
        let settings: [String: String] = [
            "origin": "https://gateway.example", "token": token, "revision": UUID().uuidString,
            "expiresAt": now.addingTimeInterval(30).ISO8601Format(), "mode": "live", "inputScope": "confirmedImage",
        ]
        try JSONEncoder().encode(settings).write(to: file)

        XCTAssertNil(ManagedScreenshotSession.provisioned(at: now.addingTimeInterval(31), in: directory,
                                                           rememberIn: preferenceDirectory))
        XCTAssertTrue(ManagedScreenshotSession.remembersManagedPath(in: preferenceDirectory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let remainingFiles = try FileManager.default.contentsOfDirectory(at: preferenceDirectory, includingPropertiesForKeys: nil)
        XCTAssertEqual(remainingFiles.count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(remainingFiles.first)).count, 0)

        try JSONEncoder().encode(settings.merging(["expiresAt": now.addingTimeInterval(180).ISO8601Format()]) { _, new in new })
            .write(to: file)
        let renewed = ManagedScreenshotSession.provisioned(at: now.addingTimeInterval(31), in: directory,
                                                            rememberIn: preferenceDirectory)
        XCTAssertEqual(renewed?.authorization.inputScope, .confirmedImage)
    }

    func testOnlyTheApprovedPracticeExcerptCanLeaveTheDevice() throws {
        let session = try XCTUnwrap(ManagedScreenshotSession(
            origin: "http://127.0.0.1:8766", token: token, expiresAt: now.addingTimeInterval(60),
            allowLoopback: true, now: now
        ))
        let requestID = UUID()
        let request = try session.request(id: requestID, excerpt: "MEET AT THREE ？", at: now)
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:8766/v1/managed/workspace")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
        XCTAssertEqual(body, ["request_id": requestID.uuidString.lowercased(), "excerpt": "MEET AT THREE ？"])
        XCTAssertThrowsError(try session.request(id: requestID, excerpt: "Unrelated conversation", at: now))
        XCTAssertThrowsError(try session.request(id: requestID, excerpt: "MEET AT THREE?", at: now.addingTimeInterval(60)))
    }

    func testConfirmedExcerptSessionSendsEditedTextVerbatim() throws {
        let session = try XCTUnwrap(ManagedScreenshotSession(
            origin: "https://gateway.example", token: token, expiresAt: now.addingTimeInterval(60),
            mode: .live, inputScope: .confirmedExcerpt, allowLoopback: false, now: now
        ))
        let edited = "  改成週五下午四點？\n地點：校門口。  "
        let request = try session.request(id: UUID(), excerpt: edited, at: now)
        let data = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
        XCTAssertEqual(body["excerpt"].map { Array($0.utf8) }, Array(edited.utf8))
        XCTAssertThrowsError(try session.request(id: UUID(), excerpt: " \n\t", at: now))
        XCTAssertThrowsError(try session.request(id: UUID(), excerpt: "Meeting\u{0000} details", at: now))
        XCTAssertThrowsError(try session.request(id: UUID(), excerpt: String(repeating: "字", count: 683), at: now))
        XCTAssertNil(ManagedScreenshotSession(
            origin: "https://gateway.example", token: token, expiresAt: now.addingTimeInterval(60),
            mode: .fixture, inputScope: .confirmedExcerpt, allowLoopback: false, now: now
        ))
    }

    func testValidatesTransportAndRejectsUnboundOrMislabeledResults() throws {
        for origin in ["http://192.168.1.2:8766", "https://user@gateway.example", "https://gateway.example/path",
                       "https://gateway.example?secret=1"] {
            XCTAssertNil(ManagedScreenshotSession(origin: origin, token: token, expiresAt: now.addingTimeInterval(1),
                                                 allowLoopback: true, now: now))
        }
        XCTAssertNil(ManagedScreenshotSession(origin: "http://127.0.0.1:8766", token: token,
                                             expiresAt: now.addingTimeInterval(1), allowLoopback: false, now: now))
        XCTAssertNil(ManagedScreenshotSession(origin: "http://127.0.0.1:8766", token: token,
                                             expiresAt: now.addingTimeInterval(1), mode: .live,
                                             allowLoopback: true, now: now))
        let request = UUID()
        let response: [String: Any] = [
            "request_id": request.uuidString, "mode": "fixture",
            "understanding": ["summary": "They propose three.", "uncertainty": "The place is unknown."],
            "draft": ["text": "Does three mean this afternoon?", "note": "Confirms the time."],
            "follow_up": ["question": "Is it confirmed?", "answer": "No, they posed it as a question."],
            "candidates": [
                ["strategy": "Confirm", "text": "Three works for me.", "tradeoff": "Keep it brief."],
                ["strategy": "Ask where", "text": "Three works. Where should we meet?", "tradeoff": "Adds a question."],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: response)
        XCTAssertEqual(try ManagedScreenshotSession.workspace(from: data, for: request).1.count, 2)
        XCTAssertThrowsError(try ManagedScreenshotSession.workspace(from: data, for: UUID()))
        XCTAssertEqual(try ManagedScreenshotSession.workspace(from: data, for: request).0.followUp.question, "Is it confirmed?")
        var missing = response
        missing.removeValue(forKey: "draft")
        XCTAssertThrowsError(try ManagedScreenshotSession.workspace(
            from: JSONSerialization.data(withJSONObject: missing), for: request
        ))
        let mislabeled = try JSONSerialization.data(withJSONObject: response.merging(["mode": "live"]) { _, value in value })
        XCTAssertThrowsError(try ManagedScreenshotSession.workspace(from: mislabeled, for: request))
        XCTAssertEqual(try ManagedScreenshotSession.workspace(from: mislabeled, for: request, mode: .live).1.count, 2)
        XCTAssertThrowsError(try ManagedScreenshotSession.workspace(from: data, for: request, mode: .live))
    }

    func testPinnedGatewayRefusesRedirectsAndAmbiguousResponseFraming() throws {
        let good = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}"
        XCTAssertEqual(try ManagedPinnedGateway.decodeResponse(Data(good.utf8), limit: 2), Data("{}".utf8))
        for invalid in [good.replacingOccurrences(of: "200 OK", with: "307 Temporary Redirect"),
                        good.replacingOccurrences(of: "Length: 2", with: "Length: 3"),
                        good.replacingOccurrences(of: "Content-Length:", with: "Transfer-Encoding: chunked\r\nContent-Length:")] {
            XCTAssertThrowsError(try ManagedPinnedGateway.decodeResponse(Data(invalid.utf8), limit: 2))
        }
    }

    func testEditableWorkspaceHasModelChosenInterpretationsAndReplyReactions() throws {
        let id = UUID()
        let output: [String: Any] = [
            "request_id": id.uuidString, "mode": "live",
            "understanding": ["summary": "The time is changing.", "uncertainty": "Their reason is unclear."],
            "draft": ["text": "Four works.", "note": "Brief confirmation."],
            "follow_up": ["question": "Should I check the location?", "answer": "Yes, it is missing."],
            "interpretations": [
                ["title": "Tentative proposal", "reading": "They are checking availability.",
                 "basis": "A question mark", "uncertainty": "They did not explicitly reserve it."],
            ],
            "candidates": ["Confirm", "Ask for details", "Offer a different time"].enumerated().map { index, title in
                ["strategy": title, "text": "Draft \(index)", "tradeoff": "This changes the tone.",
                 "possible_reaction": "They may appreciate the clarity."]
            },
        ]
        let data = try JSONSerialization.data(withJSONObject: output)
        let (workspace, replies) = try ManagedScreenshotSession.workspace(
            from: data, for: id, mode: .live, inputScope: .confirmedExcerpt
        )
        XCTAssertEqual(replies.count, 3)
        XCTAssertEqual(workspace.interpretations?.first?.title, "Tentative proposal")
        XCTAssertEqual(workspace.candidates.first?.possibleReaction, "They may appreciate the clarity.")
        XCTAssertThrowsError(try ManagedScreenshotSession.workspace(from: data, for: id, mode: .live))
    }

    func testImageWorkspaceUsesOnlyExplicitImageScopeAndExactBytes() throws {
        let image = Data([0xff, 0xd8, 0xff, 0xd9])
        let id = UUID()
        let session = try XCTUnwrap(ManagedScreenshotSession(
            origin: "https://gateway.example", token: token, expiresAt: now.addingTimeInterval(60),
            mode: .live, inputScope: .confirmedImage, allowLoopback: false, now: now
        ))
        let request = try session.imageRequest(id: id, jpeg: image, at: now)
        XCTAssertEqual(request.url?.path, "/v1/managed/image-workspace")
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
        XCTAssertEqual(payload, ["request_id": id.uuidString.lowercased(), "image_jpeg": image.base64EncodedString()])
        XCTAssertThrowsError(try session.request(id: id, excerpt: "Text", at: now))
        XCTAssertThrowsError(try session.imageRequest(id: id, jpeg: Data(), at: now))
        XCTAssertThrowsError(try session.imageRequest(id: id, jpeg: image, at: now.addingTimeInterval(61)))
    }

    func testFollowUpRequiresConfirmedScopeAndKeepsOneBoundedPreviousTurn() throws {
        let session = try XCTUnwrap(ManagedScreenshotSession(
            origin: "https://gateway.example", token: token, expiresAt: now.addingTimeInterval(60),
            mode: .live, inputScope: .confirmedExcerpt, allowLoopback: false, now: now
        ))
        let workspaceID = UUID()
        let previous = ManagedScreenshotSession.Turn(question: String(repeating: "問", count: 200), answer: "Earlier answer")
        let request = try session.followUpRequest(id: UUID(), workspaceID: workspaceID, excerpt: "改約四點？",
                                                   question: "我要先確認地點嗎？", previous: previous, at: now)
        XCTAssertEqual(request.url?.path, "/v1/managed/follow-up")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["workspace_id"] as? String, workspaceID.uuidString.lowercased())
        let history = try XCTUnwrap(body["history"] as? [[String: String]])
        XCTAssertEqual(history.count, 1)
        XCTAssertEqual(history[0]["question"]?.utf8.count, 279)
        XCTAssertEqual(body["question"] as? String, "我要先確認地點嗎？")
    }

    func testFollowUpRejectsTextThatExceedsTwiceEscapedProviderWire() throws {
        let session = try XCTUnwrap(ManagedScreenshotSession(
            origin: "https://gateway.example", token: token, expiresAt: now.addingTimeInterval(60),
            mode: .live, inputScope: .confirmedExcerpt, allowLoopback: false, now: now
        ))
        let excerpt = String(repeating: "\\", count: 1_024)
        let question = String(repeating: "\\", count: 240)
        XCTAssertNoThrow(try session.request(id: UUID(), excerpt: excerpt, at: now))
        XCTAssertFalse(ManagedScreenshotSession.acceptsFollowUp(excerpt: excerpt, question: question))
        XCTAssertThrowsError(try session.followUpRequest(id: UUID(), workspaceID: UUID(), excerpt: excerpt,
                                                        question: question, previous: nil, at: now))

        let providerLimit = String(repeating: "\\", count: 252) + String(repeating: "A", count: 1_543)
        let plainQuestion = String(repeating: "Q", count: 480)
        XCTAssertTrue(ManagedScreenshotSession.acceptsFollowUp(excerpt: providerLimit, question: plainQuestion))
        XCTAssertFalse(ManagedScreenshotSession.acceptsFollowUp(excerpt: providerLimit + "A", question: plainQuestion))
    }

    func testFollowUpDropsPriorTurnToKeepMultilineExcerptAndQuestionWithinProviderWire() throws {
        let session = try XCTUnwrap(ManagedScreenshotSession(
            origin: "https://gateway.example", token: token, expiresAt: now.addingTimeInterval(60),
            mode: .live, inputScope: .confirmedExcerpt, allowLoopback: false, now: now
        ))
        let excerpt = String(repeating: "Hi\n", count: 101) + String(repeating: "A", count: 1_644)
        let question = String(repeating: "Q", count: 480)
        let previous = ManagedScreenshotSession.Turn(question: String(repeating: "B", count: 100),
                                                     answer: String(repeating: "C", count: 272))
        let request = try session.followUpRequest(id: UUID(), workspaceID: UUID(), excerpt: excerpt,
                                                   question: question, previous: previous, at: now)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["history"] as? [[String: String]], [])
        XCTAssertEqual(body["excerpt"] as? String, excerpt)
        XCTAssertEqual(body["question"] as? String, question)
    }
}
