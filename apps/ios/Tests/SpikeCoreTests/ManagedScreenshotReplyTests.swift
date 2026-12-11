import XCTest
@testable import SpikeCore

final class ManagedScreenshotReplyTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 1_000)
    private let token = String(repeating: "A", count: 43)

    func testOptedInEnrollmentUsesSameFileForBothSurfacesAndFailsClosed() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let appCache = folder.appending(path: "app-cache")
        let shareCache = folder.appending(path: "share-cache")
        let group = folder.appending(path: "app-group")
        for directory in [appCache, shareCache, group] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: folder) }

        let fileName = "replykit-managed-test.json"
        XCTAssertEqual(try ManagedScreenshotSession.enrollmentFile(in: appCache, sharedContainer: group),
                       appCache.appending(path: fileName))
        XCTAssertEqual(try ManagedScreenshotSession.enrollmentFile(in: shareCache, sharedContainer: group),
                       shareCache.appending(path: fileName))
        try JSONSerialization.data(withJSONObject: enrollment(at: now)).write(to: appCache.appending(path: fileName))
        XCTAssertNotNil(ManagedScreenshotSession.provisioned(at: now, in: appCache, rememberIn: appCache))

        let shared = group.appending(path: "ReplyKitManagedEnrollment")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: false)
        let appFile = try ManagedScreenshotSession.enrollmentFile(in: appCache, sharedContainer: group)
        let shareFile = try ManagedScreenshotSession.enrollmentFile(in: shareCache, sharedContainer: group)
        XCTAssertEqual(appFile, shared.appending(path: fileName))
        XCTAssertEqual(shareFile, appFile)
        XCTAssertTrue(ManagedScreenshotSession.provisioned(at: now, in: appFile.deletingLastPathComponent(), rememberIn: appCache) == nil)
        try Data("invalid".utf8).write(to: appFile)
        XCTAssertEqual(try ManagedScreenshotSession.enrollmentFile(in: appCache, sharedContainer: group), appFile)
        XCTAssertTrue(ManagedScreenshotSession.provisioned(at: now, in: appFile.deletingLastPathComponent(), rememberIn: appCache) == nil)
        try FileManager.default.removeItem(at: appFile)
        XCTAssertEqual(try ManagedScreenshotSession.enrollmentFile(in: appCache, sharedContainer: group), appFile)
        XCTAssertTrue(ManagedScreenshotSession.provisioned(at: now, in: appFile.deletingLastPathComponent(), rememberIn: appCache) == nil)

        try FileManager.default.removeItem(at: shared)
        try Data().write(to: shared)
        XCTAssertThrowsError(try ManagedScreenshotSession.enrollmentFile(in: appCache, sharedContainer: group))
    }

    func testTwoInFlightRenewalsKeepTheSamePublishedCredentialAndRevision() async throws {
        try await verifyOverlappingRenewals(startingSequence: 3)
    }

    func testTwoInFlightFiniteRenewalsKeepTheSamePublishedCredentialAndRevision() async throws {
        try await verifyOverlappingRenewals(startingSequence: nil)
    }

    private func verifyOverlappingRenewals(startingSequence: Int?) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let timestamp = Date()
        let renewedToken = String(repeating: "C", count: 43)
        let response = try JSONSerialization.data(withJSONObject: [
            "token": renewedToken, "expires_at": timestamp.addingTimeInterval(120).ISO8601Format(),
        ])
        let sharedFile = folder.appending(path: "replykit-managed-test.json")
        try JSONSerialization.data(withJSONObject: enrollment(at: timestamp, sequence: startingSequence)).write(to: sharedFile)

        let (followerStarted, started) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (leaderFinished, finished) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { finished.finish() }
        async let follower: Void = ManagedScreenshotSession.renew(in: folder) { _, _, stillAuthorized in
            guard await stillAuthorized() else { throw ManagedScreenshotSession.Failure.invalidScope }
            started.yield(())
            started.finish()
            var iterator = leaderFinished.makeAsyncIterator()
            _ = await iterator.next()
            guard await stillAuthorized() else { throw ManagedScreenshotSession.Failure.invalidScope }
            return response
        }
        var iterator = followerStarted.makeAsyncIterator()
        _ = await iterator.next()
        try await ManagedScreenshotSession.renew(in: folder) { _, _, stillAuthorized in
            guard await stillAuthorized() else { throw ManagedScreenshotSession.Failure.invalidScope }
            return response
        }
        let firstRevision = try XCTUnwrap(ManagedScreenshotSession.provisioned(at: Date(), in: folder, rememberIn: folder)).revision
        finished.yield(())
        finished.finish()
        try await follower
        let second = try XCTUnwrap(ManagedScreenshotSession.provisioned(at: Date(), in: folder, rememberIn: folder))
        XCTAssertEqual(second.revision, firstRevision)
        XCTAssertEqual(try second.usageRequest(at: Date()).value(forHTTPHeaderField: "Authorization"), "Bearer \(renewedToken)")
        let request = try ManagedScreenshotSession.renewalRequest(at: Date(), in: folder)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["sequence"] as? Int, startingSequence.map { $0 + 2 })
    }

    func testLateRenewalCannotReplaceADifferentCredentialForTheSameSequence() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let timestamp = Date()
        let firstToken = String(repeating: "C", count: 43)
        let expiry = timestamp.addingTimeInterval(120).ISO8601Format()
        let first = try JSONSerialization.data(withJSONObject: ["token": firstToken, "expires_at": expiry])
        let conflicting = try JSONSerialization.data(withJSONObject: [
            "token": String(repeating: "D", count: 43), "expires_at": expiry,
        ])
        try JSONSerialization.data(withJSONObject: enrollment(at: timestamp))
            .write(to: folder.appending(path: "replykit-managed-test.json"))

        do {
            try await ManagedScreenshotSession.renew(in: folder) { _, _, stillAuthorized in
                try await ManagedScreenshotSession.renew(in: folder) { _, _, _ in first }
                guard await stillAuthorized() else { throw ManagedScreenshotSession.Failure.invalidScope }
                return conflicting
            }
            XCTFail("Expected a conflicting token to be rejected")
        } catch ManagedScreenshotSession.Failure.invalidResult {
        }
        let saved = try XCTUnwrap(ManagedScreenshotSession.provisioned(at: Date(), in: folder, rememberIn: folder))
        XCTAssertEqual(try saved.usageRequest(at: Date()).value(forHTTPHeaderField: "Authorization"), "Bearer \(firstToken)")
    }

    private func enrollment(at time: Date, sequence: Int? = 3) -> [String: Any] {
        var fields: [String: Any] = [
            "origin": "https://192.168.1.50:8766", "token": token, "revision": UUID().uuidString,
            "expiresAt": time.addingTimeInterval(30).ISO8601Format(), "mode": "live", "inputScope": "confirmedImage",
            "renewalToken": String(repeating: "B", count: 43),
            "certificate": Data([0]).base64EncodedString(),
        ]
        if let sequence {
            fields["renewalWithoutExpiry"] = true
            fields["renewalSequence"] = sequence
        } else {
            fields["renewalExpiresAt"] = time.addingTimeInterval(300).ISO8601Format()
        }
        return fields
    }

    func testUsageOnlyUsesConfirmedPrivateOriginAndValidatesServerCounters() throws {
        let session = try XCTUnwrap(ManagedScreenshotSession(
            origin: "https://gateway.example", token: token, expiresAt: now.addingTimeInterval(30),
            mode: .live, inputScope: .confirmedImage, allowLoopback: false, now: now
        ))
        let read = try session.usageRequest(at: now)
        XCTAssertEqual(read.httpMethod, "GET")
        XCTAssertEqual(read.url?.path, "/v1/managed/usage")
        XCTAssertEqual(read.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
        XCTAssertNil(read.httpBody)
        let update = try session.usageRequest(change: .limit(nil), at: now)
        XCTAssertEqual(update.httpMethod, "POST")
        let body = try XCTUnwrap(update.httpBody)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), #"{"limit":null}"#)
        XCTAssertThrowsError(try session.usageRequest(change: .limit(0), at: now))
        XCTAssertThrowsError(try session.usageRequest(at: now.addingTimeInterval(30)))
        XCTAssertEqual(try ManagedScreenshotSession.usage(from: Data(#"{"used":3,"limit":null}"#.utf8)).used, 3)
        XCTAssertEqual(try ManagedScreenshotSession.usage(from: Data(#"{"used":10001,"limit":null}"#.utf8)).used, 10_001)
        for invalid in [#"{"used":-1,"limit":1}"#, #"{"used":1}"#, #"{"used":1,"limit":false}"#,
                        #"{"used":1,"limit":0}"#, #"{"used":1,"limit":1000}"#, #"{"used":1,"limit":1,"token":"x"}"#] {
            XCTAssertThrowsError(try ManagedScreenshotSession.usage(from: Data(invalid.utf8)))
        }
    }

    func testExplicitUntilStoppedDemoRenewalSurvivesOneHourAndUsesNextSequence() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "replykit-managed-test.json")
        let revision = UUID().uuidString.lowercased()
        let afterHour = now.addingTimeInterval(7_200)
        let settings: [String: Any] = [
            "origin": "https://gateway.example", "token": token, "revision": revision,
            "expiresAt": now.addingTimeInterval(10).ISO8601Format(), "mode": "live", "inputScope": "confirmedImage",
            "renewalToken": String(repeating: "B", count: 43), "renewalWithoutExpiry": true, "renewalSequence": 3,
            "certificate": Data([0]).base64EncodedString(),
        ]
        try JSONSerialization.data(withJSONObject: settings).write(to: file)
        XCTAssertTrue(ManagedScreenshotSession.shouldRenewOnShare(at: afterHour, in: folder))
        XCTAssertNil(ManagedScreenshotSession.provisioned(at: afterHour, in: folder, rememberIn: folder))
        let request = try ManagedScreenshotSession.renewalRequest(at: afterHour, in: folder)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["request_id"] as? String, revision)
        XCTAssertEqual(body["sequence"] as? Int, 4)

        for invalid: [String: Any] in [
            ["renewalWithoutExpiry": false],
            ["certificate": NSNull()],
            ["inputScope": "practice"],
            ["renewalSequence": -1],
            ["renewalExpiresAt": afterHour.addingTimeInterval(60).ISO8601Format()],
        ] {
            try JSONSerialization.data(withJSONObject: settings.merging(invalid) { _, replacement in replacement }).write(to: file)
            XCTAssertThrowsError(try ManagedScreenshotSession.renewalRequest(at: afterHour, in: folder))
            XCTAssertFalse(ManagedScreenshotSession.shouldRenewOnShare(at: afterHour, in: folder))
        }
        var fresh = settings
        fresh["expiresAt"] = afterHour.addingTimeInterval(900).ISO8601Format()
        try JSONSerialization.data(withJSONObject: fresh).write(to: file)
        XCTAssertFalse(ManagedScreenshotSession.shouldRenewOnShare(at: afterHour, in: folder))
    }

    func testPhoneRenewalSurvivesExpiredSessionOnlyWithinExplicitEnrollment() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appending(path: "replykit-managed-test.json")
        let renewal = String(repeating: "B", count: 43)
        let revision = UUID()
        let settings: [String: String] = [
            "origin": "https://gateway.example", "token": token, "revision": revision.uuidString,
            "expiresAt": now.addingTimeInterval(10).ISO8601Format(), "mode": "live", "inputScope": "confirmedImage",
            "renewalToken": renewal, "renewalExpiresAt": now.addingTimeInterval(600).ISO8601Format(),
            "certificate": Data([0]).base64EncodedString(),
        ]
        try JSONEncoder().encode(settings).write(to: config)
        let afterSession = now.addingTimeInterval(11)
        XCTAssertNil(ManagedScreenshotSession.provisioned(at: afterSession, in: directory, rememberIn: directory))
        XCTAssertFalse(ManagedScreenshotSession.shouldRenewOnShare(at: afterSession, in: directory))
        let request = try ManagedScreenshotSession.renewalRequest(at: afterSession, in: directory)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/v1/managed/renew")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(renewal)")
        let body = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
        XCTAssertEqual(body, ["request_id": revision.uuidString.lowercased()])
        XCTAssertEqual(try ManagedScreenshotSession.renewalRequest(at: afterSession, in: directory).httpBody, request.httpBody)
        let afterEnrollment = now.addingTimeInterval(600)
        XCTAssertThrowsError(try ManagedScreenshotSession.renewalRequest(at: afterEnrollment, in: directory))
        XCTAssertNil(ManagedScreenshotSession.provisioned(at: afterEnrollment, in: directory, rememberIn: directory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: config.path))
    }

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

    func testPinnedGatewayDistinguishesAnUnansweredFollowUpFromOther502s() throws {
        func response(_ body: String, type: String = "application/json") -> Data {
            Data("HTTP/1.1 502 Bad Gateway\r\nContent-Type: \(type)\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8)
        }
        let unanswered = response(#"{"error":"follow_up_unanswered"}"#)
        XCTAssertThrowsError(try ManagedPinnedGateway.decodeResponse(unanswered, limit: 1_500, followUp: true)) {
            guard case .followUpUnanswered? = $0 as? ManagedScreenshotSession.Failure else {
                return XCTFail("The exact failure on the follow-up route should be actionable")
            }
        }
        let ambiguous = response(#"{"error":"upstream","error":"follow_up_unanswered"}"#)
        for (data, followUp) in [(unanswered, false), (response("{}"), true), (ambiguous, true),
                                 (response("<h1>Bad Gateway</h1>", type: "text/html"), true)] {
            XCTAssertThrowsError(try ManagedPinnedGateway.decodeResponse(data, limit: 1_500, followUp: followUp)) {
                guard case .httpStatus(502)? = $0 as? ManagedScreenshotSession.Failure else {
                    return XCTFail("Other 502s must remain transport errors")
                }
            }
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

    func testConfirmedWorkspaceSendsOnlySelectedReplyLanguageAndConfirmedContent() throws {
        let image = Data([0xff, 0xd8, 0xff, 0xd9])
        let id = UUID()
        let imageSession = try XCTUnwrap(ManagedScreenshotSession(
            origin: "https://gateway.example", token: token, expiresAt: now.addingTimeInterval(60),
            mode: .live, inputScope: .confirmedImage, allowLoopback: false, now: now
        ))
        let textSession = try XCTUnwrap(ManagedScreenshotSession(
            origin: "https://gateway.example", token: token, expiresAt: now.addingTimeInterval(60),
            mode: .live, inputScope: .confirmedExcerpt, allowLoopback: false, now: now
        ))
        let excerpt = "Three, or tomorrow? 明天下午？"
        let expectedLanguages: [(ManagedScreenshotSession.ReplyLanguage, String)] = [
            (.traditionalChinese, "zh-Hant"), (.english, "en"), (.automatic, "auto"),
        ]
        for (language, code) in expectedLanguages {
            let imageRequest = try imageSession.imageRequest(id: id, jpeg: image, replyLanguage: language, at: now)
            let imageBody = try JSONSerialization.jsonObject(with: XCTUnwrap(imageRequest.httpBody)) as? [String: String]
            XCTAssertEqual(imageBody, ["request_id": id.uuidString.lowercased(),
                                       "image_jpeg": image.base64EncodedString(), "reply_language": code])
            let textRequest = try textSession.request(id: id, excerpt: excerpt, replyLanguage: language, at: now)
            let textBody = try JSONSerialization.jsonObject(with: XCTUnwrap(textRequest.httpBody)) as? [String: String]
            XCTAssertEqual(textBody, ["request_id": id.uuidString.lowercased(), "excerpt": excerpt, "reply_language": code])
        }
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

    func testFollowUpResponseRejectsLiteralQuestionEchoButRetainsRealAnswers() throws {
        let id = UUID()
        func response(_ answer: String, for requestID: UUID = id) throws -> Data {
            try JSONEncoder().encode(["request_id": requestID.uuidString, "mode": "live", "answer": answer])
        }
        let echo = try response("「 ＨＯＷ  SHOULD\nI REPLY？ 」")
        XCTAssertThrowsError(try ManagedScreenshotSession.followUpAnswer(from: echo, for: id, question: "How should I reply?")) {
            guard case .followUpUnanswered? = $0 as? ManagedScreenshotSession.Failure else {
                return XCTFail("An echoed question must be rejected as unanswered")
            }
        }
        let confirmation = try response("可以。")
        XCTAssertEqual(try ManagedScreenshotSession.followUpAnswer(from: confirmation, for: id, question: "可以？"), "可以。")
        XCTAssertEqual(try ManagedScreenshotSession.followUpAnswer(from: response("可以"), for: id, question: "可以"), "可以")
        XCTAssertThrowsError(try ManagedScreenshotSession.followUpAnswer(from: response("ΟΣ?"), for: id, question: "ος？"))
        let accented = "A \u{0301} B?"
        XCTAssertEqual(try ManagedScreenshotSession.followUpAnswer(from: response(accented), for: id, question: "A B?"), accented)
        let groundedAnswer = "「何時？」這句是在問時間，可以請他確認是不是四點。"
        XCTAssertEqual(try ManagedScreenshotSession.followUpAnswer(from: response(groundedAnswer), for: id, question: "何時？"),
                       groundedAnswer)
        XCTAssertThrowsError(try ManagedScreenshotSession.followUpAnswer(from: response("可以。", for: UUID()),
                                                                        for: id, question: "可以？"))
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
