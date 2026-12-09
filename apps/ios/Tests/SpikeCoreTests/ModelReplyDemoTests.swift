import Foundation
import XCTest
@testable import SpikeCore

final class ModelReplyDemoTests: XCTestCase {
    private let requestID = UUID(uuidString: "819E4E4C-E120-420F-BB33-5F62609F0135")!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let token = String(repeating: "x", count: 32)

    func testRequestUsesOnlyAnAuthenticatedLoopbackAndAnOpaqueRequestID() throws {
        let demo = try XCTUnwrap(ModelReplyDemo(environment: [
            "COMM_MODEL_DEMO_TOKEN": token, "COMM_MODEL_DEMO_PORT": "9123",
        ]))
        let request = try demo.request(for: requestID)
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:9123/demo/reply")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
        let body = try XCTUnwrap(request.httpBody)
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: body), ["request_id": requestID.uuidString])
    }

    func testDemoRequiresValidExplicitConfiguration() throws {
        XCTAssertNil(ModelReplyDemo(environment: [:]))
        XCTAssertNil(ModelReplyDemo(environment: ["COMM_MODEL_DEMO_TOKEN": token + "\n"]))
        for port in ["", "0", "65536", "+8765", "https://example.com"] {
            XCTAssertNil(ModelReplyDemo(environment: ["COMM_MODEL_DEMO_TOKEN": token, "COMM_MODEL_DEMO_PORT": port]))
        }
        let demo = try XCTUnwrap(ModelReplyDemo(environment: ["COMM_MODEL_DEMO_TOKEN": token]))
        XCTAssertEqual(try demo.request(for: requestID).url?.port, 8765)
    }

    func testPreviewAcceptsBoundFutureResultsAndExplicitAbstention() throws {
        let preview = try validate(fixture())
        XCTAssertEqual(preview.source, .fixture)
        XCTAssertEqual(preview.candidates.map(\.strategy), ["Confirm directly", "Confirm and ask"])

        var openRouter = fixture()
        openRouter["model_revision"] = "openai/gpt-5.4-mini"
        XCTAssertEqual(try validate(openRouter).source, .openRouter)

        var abstention = fixture()
        abstention["status"] = "abstain"
        abstention["candidates"] = []
        abstention["limitations"] = ["provider_abstained"]
        XCTAssertTrue(try validate(abstention).candidates.isEmpty)
    }

    func testRejectsStaleUnboundOversizedAndMalformedResponses() throws {
        for (key, value): (String, Any) in [
            ("expires_at", stamp(now)), ("request_id", UUID().uuidString),
            ("expires_at", stamp(now.addingTimeInterval(31))),
            ("conversation_id", "wrong-conversation"), ("session_id", "wrong-session"),
            ("context_version", 5), ("draft_version", 3), ("model_revision", ""),
            ("model_revision", "unrecognized-model"),
            ("status", "blocked"), ("status", "abstain"), ("skill_versions", ["unexpected-skill"]),
        ] {
            var modified = fixture()
            modified[key] = value
            XCTAssertThrowsError(try validate(modified), key)
        }
        var modified = fixture()
        modified["candidates"] = [candidate("Same"), candidate("same")]
        XCTAssertThrowsError(try validate(modified))
        modified["candidates"] = [candidate("First"), candidate("Second", evidence: ["unknown-source"])]
        XCTAssertThrowsError(try validate(modified))
        XCTAssertThrowsError(try ModelReplyDemo.preview(
            from: Data(repeating: 0, count: 65_537), requestID: requestID, now: now
        ))
    }

    private func validate(_ value: [String: Any]) throws -> ModelReplyDemo.Preview {
        try ModelReplyDemo.preview(from: JSONSerialization.data(withJSONObject: value), requestID: requestID, now: now)
    }

    private func fixture() -> [String: Any] {
        [
            "request_id": requestID.uuidString,
            "conversation_id": "synthetic-conversation-1",
            "session_id": "synthetic-session-1",
            "context_version": 4,
            "draft_version": 2,
            "expires_at": stamp(now.addingTimeInterval(30)),
            "status": "ok",
            "candidates": [candidate("Confirm directly"), candidate("Confirm and ask")],
            "facts": [],
            "hypotheses": [],
            "limitations": [],
            "model_revision": "synthetic-gateway-v1",
            "skill_versions": [],
        ]
    }

    private func candidate(_ strategy: String, evidence: [String] = ["synthetic-source-1"]) -> [String: Any] {
        [
            "intent": "Confirm the practice time.",
            "strategy": strategy,
            "style": "brief",
            "text": "3 works for me.",
            "tradeoff": "This is brief.",
            "evidence_refs": evidence,
        ]
    }

    private func stamp(_ date: Date) -> String {
        date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .colon))
    }
}
