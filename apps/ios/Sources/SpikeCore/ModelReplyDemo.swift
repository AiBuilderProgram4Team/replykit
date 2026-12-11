import Foundation

#if SWIFT_PACKAGE || (DEBUG && targetEnvironment(simulator))
struct ModelReplyDemo {
    enum Source: String, Decodable {
        case fixture = "synthetic-gateway-v1"
        case openRouter = "openai/gpt-5.4-mini"
    }

    struct Candidate: Decodable {
        let intent: String
        let strategy: String
        let style: String
        let text: String
        let tradeoff: String
        let evidenceRefs: [String]

        fileprivate var isValid: Bool {
            [intent, strategy, style, text, tradeoff].allSatisfy {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            } && evidenceRefs.allSatisfy { $0 == "synthetic-source-1" }
        }
    }

    struct Preview {
        let candidates: [Candidate]
        let source: Source
        let expiresAt: Date
    }

    private struct WireResult: Decodable {
        enum Status: String, Decodable { case ok, abstain }

        let requestId: UUID
        let conversationId: String
        let sessionId: String
        let contextVersion: Int
        let draftVersion: Int
        let expiresAt: String
        let status: Status
        let candidates: [Candidate]
        let facts: [String]
        let hypotheses: [String]
        let limitations: [String]
        let modelRevision: Source
        let skillVersions: [String]
    }

    private struct RequestBody: Encodable {
        let request_id: UUID
    }

    private enum Failure: Error { case unavailable, invalidResult }
    private static let responseLimit = 65_536

    private let endpoint: URL
    private let token: String

    init?(environment: [String: String]) {
        let rawPort = environment["COMM_MODEL_DEMO_PORT"] ?? "8765"
        guard let token = environment["COMM_MODEL_DEMO_TOKEN"],
              token.range(of: #"\A[A-Za-z0-9_-]{32,256}\z"#, options: .regularExpression) != nil,
              rawPort.utf8.allSatisfy({ (48...57).contains($0) }),
              let port = Int(rawPort), (1...65_535).contains(port),
              let endpoint = URL(string: "http://127.0.0.1:\(port)/demo/reply") else { return nil }
        self.endpoint = endpoint
        self.token = token
    }

    func request(for requestID: UUID) throws -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(RequestBody(request_id: requestID))
        return request
    }

    func reply(for requestID: UUID) async throws -> Preview {
        try Task.checkCancellation()
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config, delegate: RejectRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let (bytes, response) = try await session.bytes(for: request(for: requestID))
        guard let response = response as? HTTPURLResponse,
              response.statusCode == 200,
              response.mimeType == "application/json",
              response.expectedContentLength <= Self.responseLimit else { throw Failure.unavailable }
        var data = Data()
        for try await byte in bytes {
            guard data.count < Self.responseLimit else { throw Failure.invalidResult }
            data.append(byte)
        }
        try Task.checkCancellation()
        return try Self.preview(from: data, requestID: requestID, now: Date())
    }

    static func preview(from data: Data, requestID: UUID, now: Date) throws -> Preview {
        guard data.count <= responseLimit else { throw Failure.invalidResult }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let result = try decoder.decode(WireResult.self, from: data)
        let expiry = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(result.expiresAt))
            ?? (try? Date.ISO8601FormatStyle().parse(result.expiresAt))
        guard result.requestId == requestID,
              result.conversationId == "synthetic-conversation-1", result.sessionId == "synthetic-session-1",
              result.contextVersion == 4, result.draftVersion == 2,
              result.skillVersions.isEmpty, let expiry,
              expiry > now, expiry <= now.addingTimeInterval(30) else { throw Failure.invalidResult }

        switch result.status {
        case .ok:
            let strategies = Set(result.candidates.map { $0.strategy.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
            guard strategies.count >= 2, result.candidates.allSatisfy(\.isValid) else { throw Failure.invalidResult }
        case .abstain:
            guard result.candidates.isEmpty else { throw Failure.invalidResult }
        }
        return Preview(candidates: result.candidates, source: result.modelRevision, expiresAt: expiry)
    }
}
#endif

struct SelfHostedGatewayHealth: Sendable {
    #if SWIFT_PACKAGE || (DEBUG && targetEnvironment(simulator))
    static let loopback = SelfHostedGatewayHealth(endpoint: URL(string: "http://127.0.0.1:8765/healthz")!)
    #endif

    private let endpoint: URL
    let normalizedOrigin: String?
    private static let responseLimit = 128

    private init(endpoint: URL, normalizedOrigin: String? = nil) {
        self.endpoint = endpoint
        self.normalizedOrigin = normalizedOrigin
    }

    init?(origin: String) {
        let input = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        let originText = input.hasSuffix("/") ? input.dropLast() : input[...]
        guard input.utf8.count <= 512, !input.contains("%"), !originText.hasSuffix(":"),
              var components = URLComponents(string: input),
              components.scheme?.lowercased() == "https", let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              components.percentEncodedPath.isEmpty || components.percentEncodedPath == "/",
              components.rangeOfPort == nil || components.port.map({ (1...65_535).contains($0) }) == true else { return nil }
        components.scheme = "https"
        components.path = ""
        guard let origin = components.url else { return nil }
        self.init(endpoint: origin.appending(path: "healthz"), normalizedOrigin: origin.absoluteString)
    }

    var request: URLRequest {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        return request
    }

    func check() async throws -> Bool {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 2
        config.timeoutIntervalForResource = 2
        let session = URLSession(configuration: config, delegate: RejectRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let (bytes, response) = try await session.bytes(for: request)
        guard accepts(response) else { return false }
        var body = Data()
        for try await byte in bytes {
            guard body.count < Self.responseLimit else { return false }
            body.append(byte)
        }
        try Task.checkCancellation()
        return isHealthy(body, response: response)
    }

    func isHealthy(_ body: Data, response: URLResponse) -> Bool {
        accepts(response) && body.count <= Self.responseLimit &&
            (try? JSONDecoder().decode([String: String].self, from: body)) == ["status": "ok"]
    }

    private func accepts(_ response: URLResponse) -> Bool {
        guard let response = response as? HTTPURLResponse else { return false }
        return response.url == endpoint && response.statusCode == 200 && response.mimeType == "application/json"
            && response.expectedContentLength <= Self.responseLimit
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let method = challenge.protectionSpace.authenticationMethod
        completionHandler(method == NSURLAuthenticationMethodServerTrust ? .performDefaultHandling : .cancelAuthenticationChallenge,
                          nil)
    }
}
