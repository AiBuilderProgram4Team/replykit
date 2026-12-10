import XCTest
@testable import SpikeCore

final class ManagedScreenshotReplyTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 1_000)
    private let token = String(repeating: "A", count: 43)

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
}
