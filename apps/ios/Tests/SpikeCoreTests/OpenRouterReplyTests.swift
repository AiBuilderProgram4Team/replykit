import Foundation
import XCTest
@testable import SpikeCore

@MainActor
final class OpenRouterReplyTests: XCTestCase {
    private let key = "sk-or-v1-synthetic-replykit-test-key"

    func testReplySendsOnlyConfirmedExcerptToFixedAzureRouteAfterControlPlaneChecks() async throws {
        let sample = "明天下午可以嗎？"
        let transport = FixtureTransport()
        let client = OpenRouterReplyClient(transport: transport.handler)

        let replies = try await client.reply(to: sample, key: key, allowDispatch: { true })
        XCTAssertEqual(replies.map(\.text), ["明天下午可以。", "你方便幾點？"])

        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.url?.absoluteString }, [
            "https://openrouter.ai/api/v1/key",
            "https://openrouter.ai/api/v1/endpoints/zdr",
            "https://openrouter.ai/api/v1/chat/completions",
        ])
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "POST"])
        XCTAssertNil(requests[0].httpBody)
        XCTAssertNil(requests[1].httpBody)
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Authorization") }, Array(repeating: "Bearer \(key)", count: 3))

        let body = try XCTUnwrap(requests[2].httpBody)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(wire["model"] as? String, "openai/gpt-5.4-mini-20260317")
        XCTAssertFalse(try XCTUnwrap(wire["stream"] as? Bool))
        XCTAssertNil(wire["tools"])
        XCTAssertNil(wire["session_id"])
        let instructions = try XCTUnwrap(wire["messages"] as? [[String: String]])
        XCTAssertEqual(instructions.map { $0["role"] }, ["system", "user"])
        XCTAssertEqual(instructions[1]["content"], sample)

        let provider = try XCTUnwrap(wire["provider"] as? [String: Any])
        XCTAssertEqual(provider["only"] as? [String], ["azure"])
        XCTAssertNil(provider["order"])
        XCTAssertEqual(provider["data_collection"] as? String, "deny")
        XCTAssertEqual(provider["allow_fallbacks"] as? Bool, false)
        XCTAssertEqual(provider["require_parameters"] as? Bool, true)
        XCTAssertEqual(provider["zdr"] as? Bool, true)
        let price = try XCTUnwrap(provider["max_price"] as? [String: Double])
        XCTAssertEqual(price, ["prompt": 0.75, "completion": 4.50, "request": 0])
        let plugins = try XCTUnwrap(wire["plugins"] as? [[String: Any]])
        XCTAssertEqual(Set(plugins.compactMap { $0["id"] as? String }), [
            "web", "response-healing", "file-parser", "pareto-router", "context-compression",
        ])
        XCTAssertTrue(plugins.allSatisfy { $0["enabled"] as? Bool == false })
        let format = try XCTUnwrap(wire["response_format"] as? [String: Any])
        let schema = try XCTUnwrap(format["json_schema"] as? [String: Any])
        XCTAssertEqual(schema["strict"] as? Bool, true)
    }

    func testMetadataProbeNeverDispatchesInferenceAndRejectsUnsafeKeyOrRoute() async throws {
        let valid = FixtureTransport()
        try await OpenRouterReplyClient(transport: valid.handler).checkConnection(key: key)
        let paths = await valid.requests.compactMap { $0.url?.path }
        XCTAssertEqual(paths, ["/api/v1/key", "/api/v1/endpoints/zdr"])

        for keyResponse in [
            #"{"data":{"is_management_key":true,"limit":1,"limit_remaining":1}}"#,
            #"{"data":{"is_management_key":false,"limit":null,"limit_remaining":null}}"#,
            #"{"data":{"is_management_key":false,"limit":1,"limit_remaining":0}}"#,
        ] {
            let invalid = FixtureTransport(keyResponse: Data(keyResponse.utf8))
            await assertFailure(.ineligibleKey) {
                try await OpenRouterReplyClient(transport: invalid.handler).checkConnection(key: self.key)
            }
            let count = await invalid.requests.count
            XCTAssertEqual(count, 1)
        }

        for changes: [String: Any] in [
            ["safety_retention": true],
            ["tag": "openai", "provider_name": "OpenAI"],
            ["supported_parameters": ["max_tokens"]],
            ["pricing": ["prompt": "0.000001", "completion": "0.0000045"]],
            ["name": "Azure | openai/gpt-5.4-mini-NEW"],
        ] {
            let invalid = FixtureTransport(catalog: try FixtureTransport.catalog(changes: changes))
            await assertFailure(.ineligibleRoute) {
                _ = try await OpenRouterReplyClient(transport: invalid.handler)
                    .reply(to: "A confirmed excerpt", key: self.key, allowDispatch: { true })
            }
            let count = await invalid.requests.count
            XCTAssertEqual(count, 2)
        }
        let alternatives = FixtureTransport(catalog: try FixtureTransport.catalog(
            otherEndpoints: [FixtureTransport.azureEndpoint.merging(
                ["tag": "azure/alternate", "safety_retention": true], uniquingKeysWith: { _, new in new }
            )]
        ))
        await assertFailure(.ineligibleRoute) {
            _ = try await OpenRouterReplyClient(transport: alternatives.handler)
                .reply(to: "A confirmed excerpt", key: self.key, allowDispatch: { true })
        }
        let alternativePaths = await alternatives.requests.compactMap { $0.url?.path }
        XCTAssertEqual(alternativePaths, paths)
    }

    func testRevokedScopeAndOversizeInputDoNotReachCompletion() async {
        let transport = FixtureTransport()
        let client = OpenRouterReplyClient(transport: transport.handler)
        let scope = ScopeCheck()
        await assertFailure(.notAuthorized) {
            _ = try await client.reply(to: "Synthetic excerpt", key: self.key, allowDispatch: { await scope.check() })
        }
        let paths = await transport.requests.compactMap { $0.url?.path }
        XCTAssertEqual(paths, ["/api/v1/key", "/api/v1/endpoints/zdr"])

        let results = FixtureTransport()
        let completedScope = ScopeCheck(activeChecks: 2)
        await assertFailure(.notAuthorized) {
            _ = try await OpenRouterReplyClient(transport: results.handler)
                .reply(to: "Synthetic excerpt", key: self.key, allowDispatch: { await completedScope.check() })
        }
        let totalPaths = await results.requests.compactMap { $0.url?.path }
        XCTAssertEqual(totalPaths, paths + ["/api/v1/chat/completions"])

        let unused = FixtureTransport()
        let unusedClient = OpenRouterReplyClient(transport: unused.handler)
        for text in ["   ", String(repeating: "字", count: OpenRouterReplyClient.maxContextBytes)] {
            await assertFailure(.invalidContext) {
                _ = try await unusedClient.reply(to: text, key: self.key, allowDispatch: { true })
            }
        }
        XCTAssertFalse(OpenRouterReplyClient.validateKey(key + "\n"))
        XCTAssertFalse(OpenRouterReplyClient.validateKey("sk-or-短"))
        XCTAssertTrue(OpenRouterReplyClient.validateKey(key))
        let count = await unused.requests.count
        XCTAssertEqual(count, 0)
    }

    func testRejectsMalformedResultToolInvocationsAndBudgetOutsideScope() async throws {
        let repeated = #"{"candidates":[{"strategy":"同一策略","text":"明天","tradeoff":"較直接"},{"strategy":"同一策略","text":"下週","tradeoff":"較委婉"}]}"#
        let extraField = #"{"candidates":[{"strategy":"確認","text":"明天","tradeoff":"較直接","extra":"unexpected"},{"strategy":"釐清","text":"下週","tradeoff":"較委婉"}]}"#
        for reply in [
            try FixtureTransport.completion(changes: ["provider": "OpenAI"]),
            try FixtureTransport.completion(changes: ["model": "openai/gpt-5.5"]),
            try FixtureTransport.completion(usageChanges: ["cost": 0.02]),
            try FixtureTransport.completion(usageChanges: ["prompt_tokens": 5000]),
            try FixtureTransport.completion(usageChanges: ["is_byok": true]),
            try FixtureTransport.completion(messageChanges: ["tool_calls": [["id": "unexpected"]]]),
            try FixtureTransport.completion(messageChanges: ["content": repeated]),
            try FixtureTransport.completion(messageChanges: ["content": extraField]),
        ] {
            let transport = FixtureTransport(completion: reply)
            await assertFailure(.invalidResult) {
                _ = try await OpenRouterReplyClient(transport: transport.handler)
                    .reply(to: "A confirmed excerpt", key: self.key, allowDispatch: { true })
            }
        }
    }

    func testDiscussionSendsOnlyTheApprovedJSONToThePinnedRoute() async throws {
        let payload = #"{"approvedExcerpt":"明天下午可以嗎？","latestQuestion":"怎麼回覆？","recentTurns":[{"question":"第一句？","answer":"簡短回答"}],"includeReplyDraft":true}"#
        let completion = try FixtureTransport.completion(messageChanges: [
            "content": #"{"answer":"回答時可先確認時間。","replyDraft":"我下午兩點可以。"}"#,
        ])
        let transport = FixtureTransport(completion: completion)
        let client = OpenRouterReplyClient(transport: transport.handler)
        let response = try await client.discuss(approvedPayload: payload, key: key, allowDispatch: { true })
        XCTAssertEqual(response, .init(answer: "回答時可先確認時間。", replyDraft: "我下午兩點可以。"))

        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.url?.path }, ["/api/v1/key", "/api/v1/endpoints/zdr", "/api/v1/chat/completions"])
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "POST"])
        XCTAssertTrue(requests.prefix(2).allSatisfy { $0.httpBody == nil })
        let body = try XCTUnwrap(requests.last?.httpBody)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try XCTUnwrap(wire["messages"] as? [[String: String]])
        XCTAssertEqual(messages.map { $0["role"] }, ["system", "user"])
        XCTAssertEqual(messages.last?["content"], payload)
        XCTAssertEqual(wire["model"] as? String, "openai/gpt-5.4-mini-20260317")
        XCTAssertEqual(wire["max_completion_tokens"] as? Int, 512)
        XCTAssertNil(wire["tools"])
        let provider = try XCTUnwrap(wire["provider"] as? [String: Any])
        XCTAssertEqual(provider["only"] as? [String], ["azure"])
        XCTAssertEqual(provider["data_collection"] as? String, "deny")
        XCTAssertEqual(provider["allow_fallbacks"] as? Bool, false)
        XCTAssertEqual(provider["zdr"] as? Bool, true)
        let format = try XCTUnwrap(wire["response_format"] as? [String: Any])
        let contract = try XCTUnwrap(format["json_schema"] as? [String: Any])
        XCTAssertEqual(contract["strict"] as? Bool, true)
        let schema = try XCTUnwrap(contract["schema"] as? [String: Any])
        XCTAssertEqual(Set(try XCTUnwrap(schema["required"] as? [String])), ["answer", "replyDraft"])
        XCTAssertEqual(schema["additionalProperties"] as? Bool, false)
    }

    func testDiscussionRevocationAndInvalidPayloadDoNotSendACompletion() async {
        let payload = #"{"approvedExcerpt":"明天下午可以嗎？","latestQuestion":"怎麼回覆？","recentTurns":[],"includeReplyDraft":false}"#
        let transport = FixtureTransport()
        let client = OpenRouterReplyClient(transport: transport.handler)
        let scope = ScopeCheck()
        await assertFailure(.notAuthorized) {
            _ = try await client.discuss(approvedPayload: payload, key: self.key, allowDispatch: { await scope.check() })
        }
        let paths = await transport.requests.compactMap { $0.url?.path }
        XCTAssertEqual(paths, ["/api/v1/key", "/api/v1/endpoints/zdr"])

        let unused = FixtureTransport()
        let unusedClient = OpenRouterReplyClient(transport: unused.handler)
        await assertFailure(.notAuthorized) {
            _ = try await unusedClient.discuss(approvedPayload: payload, key: self.key, allowDispatch: { false })
        }
        for invalid in ["Not JSON", payload.dropLast() + #", "screenshotData": "sensitive"}"#,
                        payload.replacingOccurrences(of: "false", with: "1"),
                        payload.replacingOccurrences(of: "怎麼回覆？", with: "   "),
                        payload.replacingOccurrences(of: "明天下午可以嗎？", with: String(repeating: "字", count: 2048))] {
            await assertFailure(.invalidContext) {
                _ = try await unusedClient.discuss(approvedPayload: invalid, key: self.key, allowDispatch: { true })
            }
        }
        let calls = await unused.requests.count
        XCTAssertEqual(calls, 0)
    }

    func testDiscussionAcceptsNullDraftAndRejectsInvalidOutputOrProviders() async throws {
        let payload = #"{"approvedExcerpt":"Hello.","latestQuestion":"What happened?","recentTurns":[],"includeReplyDraft":false}"#
        let safeContent = #"{"answer":"They greeted someone.","replyDraft":null}"#
        let valid = FixtureTransport(completion: try FixtureTransport.completion(messageChanges: ["content": safeContent]))
        let response = try await OpenRouterReplyClient(transport: valid.handler)
            .discuss(approvedPayload: payload, key: key, allowDispatch: { true })
        XCTAssertEqual(response, .init(answer: "They greeted someone.", replyDraft: nil))

        for completion in [
            try FixtureTransport.completion(changes: ["provider": "OpenAI"], messageChanges: ["content": safeContent]),
            try FixtureTransport.completion(usageChanges: ["cost": 0.02], messageChanges: ["content": safeContent]),
            try FixtureTransport.completion(messageChanges: ["tool_calls": [["id": "tool"]], "content": safeContent]),
            try FixtureTransport.completion(messageChanges: ["content": #"{"answer":" ","replyDraft":null}"#]),
            try FixtureTransport.completion(messageChanges: ["content": #"{"answer":"Hi","replyDraft":false}"#]),
            try FixtureTransport.completion(messageChanges: ["content": #"{"answer":"Hi"}"#]),
            try FixtureTransport.completion(messageChanges: ["content": #"{"answer":"Hi","replyDraft":null,"extra":"no"}"#]),
            try FixtureTransport.completion(messageChanges: ["content": #"{"answer":"Hi","replyDraft":" "}"#]),
        ] {
            let invalid = FixtureTransport(completion: completion)
            await assertFailure(.invalidResult) {
                _ = try await OpenRouterReplyClient(transport: invalid.handler)
                    .discuss(approvedPayload: payload, key: self.key, allowDispatch: { true })
            }
        }
    }

    private func assertFailure(_ expected: OpenRouterReplyClient.Failure, action: () async throws -> Void) async {
        do {
            try await action()
            XCTFail("Expected sanitized provider failure")
        } catch let failure as OpenRouterReplyClient.Failure {
            XCTAssertEqual(failure, expected)
        } catch {
            XCTFail("Unexpected error type")
        }
    }
}

private actor ScopeCheck {
    private var checks = 0
    private let activeChecks: Int

    init(activeChecks: Int = 1) {
        self.activeChecks = activeChecks
    }

    func check() -> Bool {
        checks += 1
        return checks <= activeChecks
    }
}

private actor FixtureTransport {
    private(set) var requests: [URLRequest] = []
    private let keyResponse: Data
    private let catalogData: Data?
    private let completionData: Data?

    init(
        keyResponse: Data = Data(#"{"data":{"is_management_key":false,"is_provisioning_key":false,"limit":1,"limit_remaining":1}}"#.utf8),
        catalog: Data? = nil,
        completion: Data? = nil
    ) {
        self.keyResponse = keyResponse
        catalogData = catalog
        completionData = completion
    }

    nonisolated var handler: OpenRouterReplyClient.Transport {
        { request, limit in try await self.send(request, limit: limit) }
    }

    func send(_ request: URLRequest, limit: Int) throws -> Data {
        requests.append(request)
        switch request.url?.path {
        case "/api/v1/key": return keyResponse
        case "/api/v1/endpoints/zdr": return try catalogData ?? Self.catalog()
        case "/api/v1/chat/completions": return try completionData ?? Self.completion()
        default: throw URLError(.badURL)
        }
    }

    static var azureEndpoint: [String: Any] {
        [
            "name": "Azure | openai/gpt-5.4-mini-20260317",
            "model_id": "openai/gpt-5.4-mini",
            "provider_name": "Azure",
            "tag": "azure",
            "status": 0,
            "safety_retention": false,
            "context_length": 400000,
            "max_completion_tokens": 128000,
            "supported_parameters": ["max_tokens", "response_format", "structured_outputs", "reasoning"],
            "pricing": ["prompt": "0.00000075", "completion": "0.0000045"],
        ]
    }

    static func catalog(changes: [String: Any] = [:], otherEndpoints: [[String: Any]] = []) throws -> Data {
        let endpoint = azureEndpoint.merging(changes, uniquingKeysWith: { _, new in new })
        return try JSONSerialization.data(withJSONObject: ["data": [endpoint] + otherEndpoints])
    }

    static func completion(
        changes: [String: Any] = [:], usageChanges: [String: Any] = [:], messageChanges: [String: Any] = [:]
    ) throws -> Data {
        let result = #"{"candidates":[{"strategy":"先確認","text":"明天下午可以。","tradeoff":"清楚簡短"},{"strategy":"先釐清","text":"你方便幾點？","tradeoff":"讓時間更明確"}]}"#
        let message = ["role": "assistant", "content": result].merging(messageChanges, uniquingKeysWith: { _, new in new })
        let usage = ["is_byok": false, "cost": 0.001, "prompt_tokens": 100, "completion_tokens": 100]
            .merging(usageChanges, uniquingKeysWith: { _, new in new })
        let response: [String: Any] = [
            "model": "openai/gpt-5.4-mini-20260317",
            "provider": "Azure",
            "usage": usage,
            "choices": [["finish_reason": "stop", "message": message]],
        ]
        return try JSONSerialization.data(withJSONObject: response.merging(changes, uniquingKeysWith: { _, new in new }))
    }
}
