import XCTest
@testable import SpikeCore

final class ManagedMemoryReviewTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let token = String(repeating: "X", count: 43)

    func testRequestRequiresExplicitPinnedEnrollmentAndSendsOnlyNumberedLiteralLines() throws {
        let id = UUID()
        let sources = [source("  明天下午四點見。\n\nI prefer email/a."), source("Please do not forward.")]
        for scope in [ManagedScreenshotSession.InputScope.confirmedImage, .confirmedExcerpt] {
            let session = try session(scope: scope)
            let request = try session.memoryReviewRequest(id: id, sources: sources, at: now)
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.absoluteString, "https://192.0.2.20/v1/managed/memory-review")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
            let data = try XCTUnwrap(request.httpBody)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(body.keys), ["request_id", "lines"])
            XCTAssertEqual(body["request_id"] as? String, id.uuidString.lowercased())
            XCTAssertEqual(body["lines"] as? [String], ["  明天下午四點見。", "", "I prefer email/a.", "Please do not forward."])
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("\\/"))
            XCTAssertThrowsError(try session.memoryReviewRequest(id: id, sources: sources, at: now.addingTimeInterval(60)))
        }

        let optedOut = try session(memoryReview: false)
        XCTAssertFalse(optedOut.authorization.memoryReview)
        XCTAssertThrowsError(try optedOut.memoryReviewRequest(id: id, sources: sources, at: now))
        XCTAssertNotEqual(optedOut.authorization, try session(revision: optedOut.revision).authorization)
        for inactive in [try session(certificate: nil), try session(scope: .practice), try session(mode: .fixture, scope: .practice)] {
            XCTAssertFalse(inactive.authorization.memoryReview)
            XCTAssertThrowsError(try inactive.memoryReviewRequest(id: id, sources: sources, at: now))
        }
    }

    func testSourcePreflightRejectsEmptyControlledOrOversizedInputWithoutClipping() throws {
        XCTAssertNoThrow(try ManagedScreenshotSession.validateMemoryReviewSources([source(String(repeating: "/", count: 5_996))]))
        for sources in [
            [], [source(" \n  ")], [source("Tomorrow\r")], [source("Tomorrow\u{0085}")],
            [source(String(repeating: "/", count: 5_997))], [source(String(repeating: "\"", count: 3_000))],
            [source(Array(repeating: "a", count: 161).joined(separator: "\n"))],
        ] {
            XCTAssertThrowsError(try ManagedScreenshotSession.validateMemoryReviewSources(sources))
            XCTAssertThrowsError(try session().memoryReviewRequest(id: UUID(), sources: sources, at: now))
        }
    }

    func testResultIsRequestBoundAndMapsOnlyToOriginalSourceLines() throws {
        let id = UUID()
        let sources = [source("明天下午四點見。\n\nI prefer email."), source("Please do not forward.")]
        let findings = #"[{"topic":"timing","line_ids":[1]},{"topic":"preference","line_ids":[3]},{"topic":"boundary","line_ids":[4]}]"#
        let output = try ManagedScreenshotSession.memoryReviewOutput(from: response(id, findings: findings), for: id, sources: sources)
        XCTAssertEqual(output.findings.map(\.statement), ["明天下午四點見。", "I prefer email.", "Please do not forward."])
        XCTAssertEqual(output.findings.map(\.evidenceNumbers), [[1], [1], [2]])
        XCTAssertTrue(try ManagedScreenshotSession.memoryReviewOutput(from: response(id, findings: "[]"), for: id, sources: sources).findings.isEmpty)

        let invalidFindings = [
            #"[{"topic":"timing","line_ids":[2]}]"#, #"[{"topic":"boundary","line_ids":[5]}]"#,
            #"[{"topic":"timing","line_ids":[0]}]"#, #"[{"topic":"timing","line_ids":[true]}]"#,
            #"[{"topic":"timing","line_ids":[1.0]}]"#, #"[{"topic":"timing","line_ids":["1"]}]"#,
            #"[{"topic":"timing","line_ids":[1,1]}]"#, #"[{"topic":"timing","line_ids":[]}]"#,
            #"[{"topic":"timing","line_ids":[1]},{"topic":"timing","line_ids":[3]}]"#,
            #"[{"topic":"diagnosis","line_ids":[1]}]"#,
            #"[{"topic":"timing","line_ids":[1],"summary":"Invented statement"}]"#,
        ]
        for findings in invalidFindings {
            XCTAssertThrowsError(try ManagedScreenshotSession.memoryReviewOutput(from: response(id, findings: findings), for: id, sources: sources), findings)
        }
        for data in [response(UUID(), findings: findings), response(id, findings: findings, mode: "fixture"),
                     Data("{\"extra\": true,\(String(decoding: response(id, findings: findings).dropFirst(), as: UTF8.self))".utf8)] {
            XCTAssertThrowsError(try ManagedScreenshotSession.memoryReviewOutput(from: data, for: id, sources: sources))
        }
    }

    func testProvisionedCapabilityDefaultsOffAndRenewalStopsAtEnrollmentDeadline() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "replykit-managed-test.json")
        var config: [String: Any] = [
            "origin": "https://192.0.2.20", "token": token, "revision": UUID().uuidString,
            "expiresAt": now.addingTimeInterval(10).ISO8601Format(), "mode": "live", "inputScope": "confirmedImage",
            "renewalToken": String(repeating: "Y", count: 43), "renewalExpiresAt": now.addingTimeInterval(600).ISO8601Format(),
            "certificate": Data([0]).base64EncodedString(),
        ]
        try JSONSerialization.data(withJSONObject: config).write(to: file)
        let afterSession = now.addingTimeInterval(11)
        XCTAssertEqual(ManagedScreenshotSession.provisioned(at: now, in: directory, rememberIn: directory)?.authorization.memoryReview, false)
        XCTAssertFalse(ManagedScreenshotSession.supportsMemoryReviewRenewal(at: afterSession, in: directory))
        config["memoryReview"] = true
        try JSONSerialization.data(withJSONObject: config).write(to: file)
        XCTAssertEqual(ManagedScreenshotSession.provisioned(at: now, in: directory, rememberIn: directory)?.authorization.memoryReview, true)
        XCTAssertTrue(ManagedScreenshotSession.supportsMemoryReviewRenewal(at: afterSession, in: directory))
        XCTAssertFalse(ManagedScreenshotSession.supportsMemoryReviewRenewal(at: now.addingTimeInterval(600), in: directory))
    }

    func testSameRevisionCannotReplaceTheExactApprovedAuthority() throws {
        let revision = UUID()
        let original = try session(revision: revision)
        XCTAssertTrue(original.matchesMemoryReviewAuthority(try session(revision: revision)))
        for replacement in [
            try session(memoryReview: false, revision: revision),
            try session(scope: .confirmedExcerpt, revision: revision),
            try session(certificate: Data([1]), revision: revision),
            try session(authority: Data([1]), revision: revision),
            try session(revision: revision, origin: "https://192.0.2.21"),
            try session(revision: revision, bearer: String(repeating: "Z", count: 43)),
            try session(revision: revision, lifetime: 59),
            try session(),
        ] {
            XCTAssertFalse(original.matchesMemoryReviewAuthority(replacement))
        }
    }

    func testDenialImmediatelyBeforeDispatchCannotReachTheTransport() async throws {
        let current = Date()
        let session = try XCTUnwrap(ManagedScreenshotSession(
            origin: "https://127.0.0.1:1", token: token, expiresAt: current.addingTimeInterval(60),
            certificate: Data([0]), mode: .live, inputScope: .confirmedImage, memoryReview: true, allowLoopback: false, now: current
        ))
        do {
            _ = try await session.memoryReview(id: UUID(), sources: [source("We meet on Tuesday.")], allowDispatch: { false })
            XCTFail("A denied dispatch returned a result")
        } catch ManagedScreenshotSession.Failure.invalidScope {
        } catch {
            XCTFail("Authorization should deny before transport: \(error)")
        }
    }

    private func session(mode: ManagedScreenshotSession.Mode = .live,
                         scope: ManagedScreenshotSession.InputScope = .confirmedImage,
                         certificate: Data? = Data([0]), authority: Data? = nil, memoryReview: Bool = true,
                         revision: UUID = UUID(), origin: String = "https://192.0.2.20", bearer: String? = nil,
                         lifetime: TimeInterval = 60) throws -> ManagedScreenshotSession {
        try XCTUnwrap(ManagedScreenshotSession(
            origin: origin, token: bearer ?? token, revision: revision, expiresAt: now.addingTimeInterval(lifetime),
            certificate: certificate, certificateAuthority: authority, mode: mode, inputScope: scope,
            memoryReview: memoryReview, allowLoopback: false, now: now
        ))
    }

    private func source(_ text: String) -> PersonMemoryReviewInput.Source {
        .init(recordID: UUID(), recordedAt: now, coverage: .savedExcerpt, text: text)
    }

    private func response(_ id: UUID, findings: String, mode: String = "live") -> Data {
        Data(#"{"request_id":"\#(id.uuidString.lowercased())","mode":"\#(mode)","findings":\#(findings)}"#.utf8)
    }
}
