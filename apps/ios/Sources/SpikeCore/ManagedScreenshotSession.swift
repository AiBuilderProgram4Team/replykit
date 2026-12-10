#if DEBUG || SWIFT_PACKAGE
import Foundation
import Network
import Security

struct ManagedScreenshotSession: Sendable {
    enum Mode: String, Decodable, Sendable {
        case fixture
        case live
    }

    struct Workspace: Decodable, Sendable {
        struct Understanding: Decodable, Sendable { let summary: String; let uncertainty: String }
        struct Draft: Decodable, Sendable { let text: String; let note: String }
        struct FollowUp: Decodable, Sendable { let question: String; let answer: String }

        let understanding: Understanding
        let draft: Draft
        let followUp: FollowUp
    }

    private struct Configuration: Decodable {
        let origin: String
        let token: String
        let revision: UUID
        let expiresAt: Date
        let certificate: Data?
        let certificateAuthority: Data?
        let mode: Mode?
    }

    private let endpoint: URL
    private let token: String
    let revision: UUID
    let mode: Mode
    private let expiresAt: Date
    private let certificate: Data?
    private let certificateAuthority: Data?
    private static let responseLimit = 16_384

    init?(origin: String, token: String, revision: UUID = UUID(), expiresAt: Date,
          certificate: Data? = nil, certificateAuthority: Data? = nil, mode: Mode = .fixture,
          allowLoopback: Bool, now: Date) {
        guard let components = URLComponents(string: origin), let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              ["", "/"].contains(components.percentEncodedPath),
              components.port.map({ (1...65_535).contains($0) }) ?? true,
              components.scheme == "https"
                  || (allowLoopback && mode == .fixture && components.scheme == "http" && host == "127.0.0.1"),
              token.range(of: #"\A[A-Za-z0-9_-]{32,256}\z"#, options: .regularExpression) != nil,
              expiresAt > now, expiresAt <= now.addingTimeInterval(15 * 60),
              certificate.map({ components.scheme == "https" && (1...4_096).contains($0.count) }) ?? true,
              certificateAuthority.map({ certificate != nil && (1...4_096).contains($0.count) }) ?? true,
              let url = components.url else { return nil }
        endpoint = url.appending(path: "v1/managed/workspace")
        self.token = token
        self.revision = revision
        self.mode = mode
        self.expiresAt = expiresAt
        self.certificate = certificate
        self.certificateAuthority = certificateAuthority
    }

    static func provisioned(at now: Date) -> Self? {
        #if targetEnvironment(simulator)
        let simulator = true
        #else
        let simulator = false
        #endif
        let file = URL.cachesDirectory.appending(path: "replykit-managed-test.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: 16_385), bytes.count <= 16_384,
              let fixture = try? decoder.decode(Configuration.self, from: bytes) else { return nil }
        if fixture.expiresAt <= now {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        return Self(origin: fixture.origin, token: fixture.token, revision: fixture.revision,
                    expiresAt: fixture.expiresAt, certificate: fixture.certificate,
                    certificateAuthority: fixture.certificateAuthority, mode: fixture.mode ?? .fixture,
                    allowLoopback: simulator, now: now)
    }

    static func supports(_ excerpt: String) -> Bool {
        guard excerpt.utf8.count <= 128 else { return false }
        let normalized = excerpt.replacingOccurrences(of: "？", with: "?")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return normalized == "MEET AT THREE?" || normalized == "MEET AT THREE ?"
    }

    func request(id: UUID, excerpt: String, at now: Date) throws -> URLRequest {
        guard Self.supports(excerpt), now < expiresAt else { throw Failure.invalidScope }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(["request_id": id.uuidString.lowercased(), "excerpt": excerpt])
        return request
    }

    func workspace(id: UUID, excerpt: String, allowDispatch: @Sendable () async -> Bool)
        async throws -> (Workspace, [OfflineReply]) {
        let request = try request(id: id, excerpt: excerpt, at: Date())
        guard await allowDispatch() else { throw Failure.invalidScope }
        try Task.checkCancellation()
        let data: Data
        if let certificate {
            data = try await ManagedPinnedGateway.response(
                to: request, leaf: certificate, authority: certificateAuthority ?? certificate, limit: Self.responseLimit,
                allowDispatch: { await allowDispatch() && Date() < expiresAt }
            )
        } else {
            data = try await load(request)
        }
        try Task.checkCancellation()
        guard Date() < expiresAt, await allowDispatch() else { throw Failure.invalidScope }
        return try Self.workspace(from: data, for: id, mode: mode)
    }

    private func load(_ request: URLRequest) async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 18
        configuration.timeoutIntervalForResource = 18
        let session = URLSession(configuration: configuration, delegate: ManagedScreenshotTransport(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse, response.url == endpoint,
              response.mimeType == "application/json", response.expectedContentLength <= Self.responseLimit
        else { throw Failure.unavailable }
        guard response.statusCode == 200 else { throw Failure.httpStatus(response.statusCode) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < Self.responseLimit else { throw Failure.invalidResult }
            data.append(byte)
        }
        return data
    }

    static func workspace(from data: Data, for id: UUID, mode: Mode = .fixture) throws -> (Workspace, [OfflineReply]) {
        guard data.count <= responseLimit,
              let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(body.keys) == ["request_id", "mode", "candidates", "understanding", "draft", "follow_up"],
              let identifier = body["request_id"] as? String, UUID(uuidString: identifier) == id,
              body["mode"] as? String == mode.rawValue, let candidates = body["candidates"] as? [[String: String]],
              candidates.count == 2 else { throw Failure.invalidResult }
        let replies = try candidates.map { candidate in
            guard Set(candidate.keys) == ["strategy", "text", "tradeoff"],
                  let strategy = candidate["strategy"], let text = candidate["text"],
                  let tradeoff = candidate["tradeoff"] else { throw Failure.invalidResult }
            return OfflineReply(strategy: strategy, text: text, tradeoff: tradeoff)
        }
        guard OfflineReply.isValidModelPair(replies) else { throw Failure.invalidResult }
        for (section, fields) in ["understanding": ["summary", "uncertainty"], "draft": ["text", "note"],
                                  "follow_up": ["question", "answer"]] {
            guard let values = body[section] as? [String: String], Set(values.keys) == Set(fields),
                  values.values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          && $0.utf8.count <= 1_500 }) else { throw Failure.invalidResult }
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return (try decoder.decode(Workspace.self, from: data), replies)
    }

    enum Failure: Error {
        case invalidScope, unavailable, invalidResult
        case httpStatus(Int)
    }
}

private final class ManagedScreenshotTransport: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

enum ManagedPinnedGateway {
    private static let maximumHeaderBytes = 4_096
    private typealias Failure = ManagedScreenshotSession.Failure

    static func response(to request: URLRequest, leaf: Data, authority: Data, limit: Int,
                         allowDispatch: @Sendable () async -> Bool) async throws -> Data {
        guard let url = request.url, url.scheme == "https", let host = url.host,
              let address = IPv4Address(host), let port = NWEndpoint.Port(rawValue: UInt16(url.port ?? 443)),
              let authentication = request.value(forHTTPHeaderField: "Authorization"),
              let body = request.httpBody else { throw Failure.unavailable }
        let queue = DispatchQueue(label: "local.communication.managed-test-tls")
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, host)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, completion in
            let trust = sec_trust_copy_ref(trust).takeRetainedValue()
            completion(verify(trust, host: host, leaf: leaf, authority: authority))
        }, queue)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        let connection = NWConnection(host: .ipv4(address), port: port, using: parameters)
        return try await withTaskCancellationHandler {
            defer { connection.cancel() }
            try await waitForTLS(connection, queue: queue)
            guard await allowDispatch() else { throw Failure.invalidScope }
            try Task.checkCancellation()
            let lines = ["POST \(url.path) HTTP/1.1", "Host: \(host):\(port.rawValue)",
                         "Authorization: \(authentication)", "Content-Type: application/json",
                         "Content-Length: \(body.count)", "Connection: close", "", ""]
            let wire = Data(lines.joined(separator: "\r\n").utf8) + body
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.send(content: wire, completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                })
            }
            var received = Data()
            let maximum = limit + maximumHeaderBytes
            while received.count <= maximum {
                let (chunk, complete) = try await receive(connection, limit: min(4_096, maximum + 1 - received.count))
                received.append(chunk)
                if complete { return try decodeResponse(received, limit: limit) }
            }
            throw Failure.invalidResult
        } onCancel: {
            connection.cancel()
        }
    }

    private static func waitForTLS(_ connection: NWConnection, queue: DispatchQueue) async throws {
        let (states, update) = AsyncStream.makeStream(of: NWConnection.State.self, bufferingPolicy: .bufferingNewest(1))
        connection.stateUpdateHandler = { update.yield($0) }
        defer {
            connection.stateUpdateHandler = nil
            update.finish()
        }
        try Task.checkCancellation()
        connection.start(queue: queue)
        for await state in states {
            switch state {
            case .ready: return
            case let .waiting(error), let .failed(error): throw error
            case .cancelled: throw CancellationError()
            default: continue
            }
        }
        throw CancellationError()
    }

    private static func verify(_ trust: SecTrust, host: String, leaf: Data, authority: Data) -> Bool {
        guard let anchor = SecCertificateCreateWithData(nil, authority as CFData),
              SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString)) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil),
              let received = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else { return false }
        return SecCertificateCopyData(received) as Data == leaf
    }

    private static func receive(_ connection: NWConnection, limit: Int) async throws -> (Data, Bool) {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: limit) { data, _, isComplete, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: (data ?? Data(), isComplete)) }
            }
        }
    }

    static func decodeResponse(_ data: Data, limit: Int) throws -> Data {
        guard let boundary = data.range(of: Data("\r\n\r\n".utf8)), boundary.lowerBound <= maximumHeaderBytes,
              let header = String(data: data[..<boundary.lowerBound], encoding: .ascii) else { throw Failure.invalidResult }
        let lines = header.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { throw Failure.invalidResult }
        let statusFields = statusLine.split(separator: " ", maxSplits: 2)
        guard statusFields.count >= 2, statusFields[0] == "HTTP/1.1", statusFields[1].count == 3,
              let status = Int(statusFields[1]) else { throw Failure.invalidResult }
        guard status == 200 else { throw Failure.httpStatus(status) }
        let fields = lines.dropFirst().map { $0.split(separator: ":", maxSplits: 1).map(String.init) }
        guard !fields.contains(where: { $0.first?.lowercased() == "transfer-encoding" }) else { throw Failure.invalidResult }
        let contentLength = fields.filter { $0.first?.lowercased() == "content-length" }
        let contentType = fields.filter { $0.first?.lowercased() == "content-type" }
        let body = data[boundary.upperBound...]
        guard contentLength.count == 1, contentLength[0].count == 2,
              Int(contentLength[0][1].trimmingCharacters(in: .whitespaces)) == body.count,
              body.count <= limit, contentType.count == 1, contentType[0].count == 2,
              contentType[0][1].trimmingCharacters(in: .whitespaces).lowercased() == "application/json"
        else { throw Failure.invalidResult }
        return Data(body)
    }
}
#endif
