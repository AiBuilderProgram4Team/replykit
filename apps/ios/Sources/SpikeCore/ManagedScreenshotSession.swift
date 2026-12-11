#if DEBUG || SWIFT_PACKAGE
import Foundation
import Network
import Security

struct ManagedScreenshotSession: Sendable {
    enum Mode: String, Codable, Sendable {
        case fixture
        case live
    }

    enum ReplyLanguage: String, CaseIterable, Sendable {
        case traditionalChinese = "zh-Hant"
        case english = "en"
        case automatic = "auto"
    }

    enum InputScope: String, Codable, Sendable {
        case practice
        case confirmedExcerpt
        case confirmedImage

        static let maxExcerptBytes = 2_048

        func accepts(_ excerpt: String) -> Bool {
            switch self {
            case .practice:
                return ManagedScreenshotSession.supportsPracticeExcerpt(excerpt)
            case .confirmedExcerpt:
                return ManagedScreenshotSession.acceptsText(excerpt, limit: Self.maxExcerptBytes)
            case .confirmedImage:
                return false
            }
        }
    }

    struct Authorization: Equatable, Sendable {
        let revision: UUID
        let mode: Mode
        let inputScope: InputScope
    }

    struct Workspace: Decodable, Sendable {
        struct Understanding: Decodable, Sendable { let summary: String; let uncertainty: String }
        struct Draft: Decodable, Sendable { let text: String; let note: String }
        struct FollowUp: Decodable, Sendable { let question: String; let answer: String }
        struct Candidate: Decodable, Sendable { let possibleReaction: String? }
        struct Interpretation: Decodable, Sendable {
            let title: String
            let reading: String
            let basis: String
            let uncertainty: String
        }

        let understanding: Understanding
        let draft: Draft
        let followUp: FollowUp
        let candidates: [Candidate]
        let interpretations: [Interpretation]?
        let imageExcerpt: String?
    }

    struct Turn: Codable, Sendable {
        let question: String
        let answer: String
    }

    struct Usage: Decodable, Equatable, Sendable {
        let used: Int
        let limit: Int?
    }

    enum UsageChange: Sendable {
        case limit(Int?)
    }

    static let maxQuestionBytes = 480
    static let maxJPEGBytes = 204_800
    private static let providerWireBytes = 4_096
    private static let followUpProviderEnvelopeBytes = 1_014

    private struct FollowUpContent: Encodable {
        let excerpt: String
        let question: String
        let history: [Turn]
    }

    private struct Configuration: Codable {
        let origin: String
        var token: String
        var revision: UUID
        var expiresAt: Date
        let certificate: Data?
        let certificateAuthority: Data?
        let mode: Mode?
        let inputScope: InputScope?
        let renewalToken: String?
        let renewalExpiresAt: Date?
        let renewalWithoutExpiry: Bool?
        var renewalSequence: Int?
    }

    private struct Renewal {
        let transport: ManagedScreenshotSession
        let enrollmentExpiry: Date?
        let sequence: Int?

        func request() throws -> URLRequest {
            var payload: [String: Any] = ["request_id": transport.revision.uuidString.lowercased()]
            if let sequence { payload["sequence"] = sequence }
            let endpoint = transport.endpoint.deletingLastPathComponent().appending(path: "renew")
            return try transport.request(to: endpoint, body: JSONSerialization.data(withJSONObject: payload))
        }
    }

    private let endpoint: URL
    private let token: String
    let authorization: Authorization
    var revision: UUID { authorization.revision }
    var mode: Mode { authorization.mode }
    private let expiresAt: Date
    private let certificate: Data?
    private let certificateAuthority: Data?
    private static let responseLimit = 16_384

    init?(origin: String, token: String, revision: UUID = UUID(), expiresAt: Date,
          certificate: Data? = nil, certificateAuthority: Data? = nil, mode: Mode = .fixture,
          inputScope: InputScope = .practice, allowLoopback: Bool, now: Date) {
        guard let components = URLComponents(string: origin), let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              ["", "/"].contains(components.percentEncodedPath),
              components.port.map({ (1...65_535).contains($0) }) ?? true,
              inputScope == .practice || mode == .live,
              components.scheme == "https"
                  || (allowLoopback && mode == .fixture && components.scheme == "http" && host == "127.0.0.1"),
              token.range(of: #"\A[A-Za-z0-9_-]{32,256}\z"#, options: .regularExpression) != nil,
              expiresAt > now, expiresAt <= now.addingTimeInterval(15 * 60),
              certificate.map({ components.scheme == "https" && (1...4_096).contains($0.count) }) ?? true,
              certificateAuthority.map({ certificate != nil && (1...4_096).contains($0.count) }) ?? true,
              let url = components.url else { return nil }
        endpoint = url.appending(path: "v1/managed/workspace")
        self.token = token
        authorization = .init(revision: revision, mode: mode, inputScope: inputScope)
        self.expiresAt = expiresAt
        self.certificate = certificate
        self.certificateAuthority = certificateAuthority
    }

    static func remembersManagedPath(in directory: URL = .applicationSupportDirectory) -> Bool {
        FileManager.default.fileExists(atPath: directory.appending(path: "replykit-prefers-managed").path)
    }

    static func provisioned(at now: Date, in directory: URL = .cachesDirectory,
                            rememberIn preferenceDirectory: URL = .applicationSupportDirectory) -> Self? {
        #if targetEnvironment(simulator)
        let simulator = true
        #else
        let simulator = false
        #endif
        let file = directory.appending(path: "replykit-managed-test.json")
        guard let (_, fixture) = try? readConfiguration(file) else { return nil }
        let expired = fixture.expiresAt <= now
        let session = Self(origin: fixture.origin, token: fixture.token, revision: fixture.revision,
                           expiresAt: fixture.expiresAt, certificate: fixture.certificate,
                           certificateAuthority: fixture.certificateAuthority, mode: fixture.mode ?? .fixture,
                           inputScope: fixture.inputScope ?? .practice, allowLoopback: simulator,
                           now: expired ? fixture.expiresAt.addingTimeInterval(-1) : now)
        if let session, session.authorization.inputScope != .practice, !remembersManagedPath(in: preferenceDirectory) {
            try? FileManager.default.createDirectory(at: preferenceDirectory, withIntermediateDirectories: true)
            try? Data().write(to: preferenceDirectory.appending(path: "replykit-prefers-managed"), options: .atomic)
        }
        if expired {
            if renewal(fixture, at: now) == nil {
                try? FileManager.default.removeItem(at: file)
            }
            return nil
        }
        return session
    }

    private static func readConfiguration(_ file: URL) throws -> (Data, Configuration) {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let bytes = try handle.read(upToCount: 16_385), bytes.count <= 16_384 else {
            throw Failure.invalidResult
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (bytes, try decoder.decode(Configuration.self, from: bytes))
    }

    private static func renewal(_ fixture: Configuration, at now: Date) -> Renewal? {
        guard fixture.mode == .live, let scope = fixture.inputScope, scope != .practice,
              fixture.certificate != nil,
              let token = fixture.renewalToken, token != fixture.token else { return nil }
        let enrollmentExpiry: Date?
        let sequence: Int?
        if fixture.renewalWithoutExpiry == true {
            guard fixture.renewalExpiresAt == nil, let current = fixture.renewalSequence,
                  (0..<Int.max).contains(current) else { return nil }
            enrollmentExpiry = nil
            sequence = current + 1
        } else {
            guard fixture.renewalSequence == nil, let expires = fixture.renewalExpiresAt,
                  fixture.expiresAt <= expires, expires > now,
                  expires <= now.addingTimeInterval(3_600) else { return nil }
            enrollmentExpiry = expires
            sequence = nil
        }
        let requestDeadline = now.addingTimeInterval(60)
        guard let transport = Self(origin: fixture.origin, token: token, revision: fixture.revision,
                                   expiresAt: min(enrollmentExpiry ?? requestDeadline, requestDeadline),
                                   certificate: fixture.certificate, certificateAuthority: fixture.certificateAuthority,
                                   mode: .live, inputScope: scope, allowLoopback: false, now: now) else { return nil }
        return Renewal(transport: transport, enrollmentExpiry: enrollmentExpiry, sequence: sequence)
    }

    static func renewalRequest(at now: Date, in directory: URL = .cachesDirectory) throws -> URLRequest {
        let file = directory.appending(path: "replykit-managed-test.json")
        let (_, config) = try readConfiguration(file)
        guard let renewal = renewal(config, at: now) else { throw Failure.invalidScope }
        return try renewal.request()
    }

    static func shouldRenewOnShare(at now: Date, in directory: URL = .cachesDirectory) -> Bool {
        let file = directory.appending(path: "replykit-managed-test.json")
        guard let (_, config) = try? readConfiguration(file),
              config.expiresAt < now.addingTimeInterval(ManualSnapshot.lifetime) else { return false }
        return renewal(config, at: now)?.sequence != nil
    }

    static func renew(in directory: URL = .cachesDirectory) async throws {
        let file = directory.appending(path: "replykit-managed-test.json")
        let (before, config) = try readConfiguration(file)
        guard let renewal = renewal(config, at: Date()) else { throw Failure.invalidScope }
        let data: Data
        do {
            data = try await renewal.transport.send(renewal.request()) {
                (try? readConfiguration(file).0) == before
            }
        } catch Failure.httpStatus(409) {
            if renewal.sequence == nil, (try? readConfiguration(file).0) == before {
                var retry = config
                retry.revision = UUID()
                try writeConfiguration(retry, to: file)
            }
            throw Failure.httpStatus(409)
        }
        guard let response = try JSONSerialization.jsonObject(with: data) as? [String: String],
              Set(response.keys) == ["token", "expires_at"], let token = response["token"],
              token != config.token, token != config.renewalToken,
              let expiry = response["expires_at"].flatMap({ try? Date.ISO8601FormatStyle().parse($0) }),
              renewal.enrollmentExpiry.map({ expiry <= $0 }) ?? true,
              Self(origin: config.origin, token: token, expiresAt: expiry,
                   certificate: config.certificate, certificateAuthority: config.certificateAuthority,
                   mode: .live, inputScope: renewal.transport.authorization.inputScope,
                   allowLoopback: false, now: Date()) != nil,
              (try? readConfiguration(file).0) == before else { throw Failure.invalidResult }
        var updated = config
        updated.token = token
        updated.revision = UUID()
        updated.expiresAt = expiry
        updated.renewalSequence = renewal.sequence
        try writeConfiguration(updated, to: file)
    }

    private static func writeConfiguration(_ config: Configuration, to file: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        #if os(iOS)
        try encoder.encode(config).write(to: file, options: [.atomic, .completeFileProtection])
        #else
        try encoder.encode(config).write(to: file, options: .atomic)
        #endif
    }

    private static func supportsPracticeExcerpt(_ excerpt: String) -> Bool {
        guard excerpt.utf8.count <= 128 else { return false }
        let normalized = excerpt.replacingOccurrences(of: "？", with: "?")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return normalized == "MEET AT THREE?" || normalized == "MEET AT THREE ?"
    }

    static func acceptsText(_ text: String, limit: Int) -> Bool {
        let scalars = text.unicodeScalars
        return escapedLength(text) <= limit
            && scalars.contains { !$0.properties.isWhitespace }
            && scalars.allSatisfy { $0.properties.generalCategory != .control || [9, 10, 13].contains($0.value) }
    }

    private static func escapedLength(_ text: String) -> Int {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return (try? encoder.encode(text).count).map { $0 - 2 } ?? Int.max
    }

    static func acceptsFollowUp(excerpt: String, question: String) -> Bool {
        InputScope.confirmedExcerpt.accepts(excerpt) && acceptsText(question, limit: maxQuestionBytes)
            && fitsFollowUpProviderWire(excerpt: excerpt, question: question, history: [])
    }

    private static func fitsFollowUpProviderWire(excerpt: String, question: String, history: [Turn]) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let quoted = try? encoder.encode(FollowUpContent(excerpt: excerpt, question: question, history: history))
        else { return false }
        return escapedLength(String(decoding: quoted, as: UTF8.self)) <= providerWireBytes - followUpProviderEnvelopeBytes
    }

    func request(id: UUID, excerpt: String, replyLanguage: ReplyLanguage? = nil, at now: Date) throws -> URLRequest {
        guard authorization.inputScope.accepts(excerpt), now < expiresAt else { throw Failure.invalidScope }
        var fields = ["request_id": id.uuidString.lowercased(), "excerpt": excerpt]
        if authorization.inputScope == .confirmedExcerpt {
            fields["reply_language"] = replyLanguage?.rawValue
        }
        return request(to: endpoint, body: try JSONEncoder().encode(fields))
    }

    func imageRequest(id: UUID, jpeg: Data, replyLanguage: ReplyLanguage? = nil, at now: Date) throws -> URLRequest {
        guard authorization.inputScope == .confirmedImage, now < expiresAt, jpeg.count <= Self.maxJPEGBytes,
              jpeg.starts(with: [0xff, 0xd8]), jpeg.suffix(2).elementsEqual([0xff, 0xd9])
        else { throw Failure.invalidScope }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var fields = ["request_id": id.uuidString.lowercased(), "image_jpeg": jpeg.base64EncodedString()]
        fields["reply_language"] = replyLanguage?.rawValue
        let body = try encoder.encode(fields)
        return request(to: endpoint.deletingLastPathComponent().appending(path: "image-workspace"), body: body)
    }

    func followUpRequest(id: UUID, workspaceID: UUID, excerpt: String, question: String,
                         previous: Turn?, at now: Date) throws -> URLRequest {
        guard authorization.inputScope != .practice, now < expiresAt,
              Self.acceptsFollowUp(excerpt: excerpt, question: question)
        else { throw Failure.invalidScope }
        struct Body: Encodable {
            let requestId: String
            let workspaceId: String
            let excerpt: String
            let question: String
            let history: [Turn]
        }
        let history = previous.map { turn in
            Turn(question: Self.prefix(turn.question, limit: 280), answer: Self.prefix(turn.answer, limit: 480))
        }.flatMap { turn -> Turn? in
            guard Self.acceptsText(turn.question, limit: 280), Self.acceptsText(turn.answer, limit: 480),
                  Self.fitsFollowUpProviderWire(excerpt: excerpt, question: question, history: [turn])
            else { return nil }
            return turn
        }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let body = try encoder.encode(Body(requestId: id.uuidString.lowercased(), workspaceId: workspaceID.uuidString.lowercased(),
                                           excerpt: excerpt, question: question, history: history.map { [$0] } ?? []))
        return request(to: endpoint.deletingLastPathComponent().appending(path: "follow-up"), body: body)
    }

    private static func prefix(_ text: String, limit: Int) -> String {
        var end = text.startIndex
        var bytes = 0
        while end < text.endIndex {
            let length = text[end].utf8.count
            guard bytes + length <= limit else { break }
            bytes += length
            text.formIndex(after: &end)
        }
        return String(text[..<end])
    }

    private func request(to endpoint: URL, body: Data) -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = body
        return request
    }

    func workspace(id: UUID, excerpt: String, replyLanguage: ReplyLanguage, allowDispatch: @escaping @Sendable () async -> Bool)
        async throws -> (Workspace, [OfflineReply]) {
        let request = try request(id: id, excerpt: excerpt, replyLanguage: replyLanguage, at: Date())
        let data = try await send(request, allowDispatch: allowDispatch)
        return try Self.workspace(from: data, for: id, mode: mode, inputScope: authorization.inputScope)
    }

    func imageWorkspace(id: UUID, jpeg: Data, replyLanguage: ReplyLanguage, allowDispatch: @escaping @Sendable () async -> Bool)
        async throws -> (Workspace, [OfflineReply]) {
        let request = try imageRequest(id: id, jpeg: jpeg, replyLanguage: replyLanguage, at: Date())
        let data = try await send(request, allowDispatch: allowDispatch)
        return try Self.workspace(from: data, for: id, mode: mode, inputScope: .confirmedImage)
    }

    func followUp(id: UUID, workspaceID: UUID, excerpt: String, question: String, previous: Turn?,
                  allowDispatch: @escaping @Sendable () async -> Bool) async throws -> String {
        let request = try followUpRequest(id: id, workspaceID: workspaceID, excerpt: excerpt, question: question,
                                          previous: previous, at: Date())
        let data = try await send(request, allowDispatch: allowDispatch)
        return try Self.followUpAnswer(from: data, for: id, question: question)
    }

    static func followUpAnswer(from data: Data, for id: UUID, question: String) throws -> String {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: String],
              Set(object.keys) == ["request_id", "mode", "answer"],
              object["request_id"].flatMap(UUID.init(uuidString:)) == id, object["mode"] == Mode.live.rawValue,
              let answer = object["answer"], answer.utf8.count <= 1_500,
              !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.invalidResult }
        let questionKey = followUpKey(question)
        if questionKey.hasSuffix("?") || questionKey.unicodeScalars.count >= 8,
           questionKey == followUpKey(answer) { throw Failure.followUpUnanswered }
        return answer
    }

    private static func followUpKey(_ text: String) -> String {
        let folded = text.precomposedStringWithCompatibilityMapping
            .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        let value = folded.unicodeScalars.split { $0.properties.isWhitespace }.map { String($0) }.joined(separator: " ")
        let quotes: [Character: Character] = ["\"": "\"", "'": "'", "“": "”", "‘": "’", "「": "」", "『": "』"]
        if value.count >= 2, let first = value.first, let last = quotes[first], last == value.last {
            return value.dropFirst().dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value
    }

    fileprivate static let followUpErrorLimit = 128

    fileprivate static func followUpFailure(from data: Data) -> Failure {
        data == Data(#"{"error":"follow_up_unanswered"}"#.utf8) ? .followUpUnanswered : .httpStatus(502)
    }

    func usageRequest(change: UsageChange? = nil, at now: Date) throws -> URLRequest {
        guard mode == .live, authorization.inputScope != .practice, now < expiresAt,
              endpoint.scheme == "https" else { throw Failure.invalidScope }
        let url = endpoint.deletingLastPathComponent().appending(path: "usage")
        switch change {
        case nil:
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return request
        case let .limit(limit):
            guard limit.map({ (1...999).contains($0) }) ?? true else { throw Failure.invalidResult }
            let body = try JSONSerialization.data(withJSONObject: ["limit": limit.map { $0 as Any } ?? NSNull()])
            return request(to: url, body: body)
        }
    }

    func usage(change: UsageChange? = nil, allowDispatch: @escaping @Sendable () async -> Bool) async throws -> Usage {
        let request = try usageRequest(change: change, at: Date())
        return try Self.usage(from: await send(request, allowDispatch: allowDispatch))
    }

    static func usage(from data: Data) throws -> Usage {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["used", "limit"],
              let usage = try? JSONDecoder().decode(Usage.self, from: data),
              usage.used >= 0, usage.limit.map({ (1...999).contains($0) }) ?? true
        else { throw Failure.invalidResult }
        return usage
    }

    private func send(_ request: URLRequest, allowDispatch: @escaping @Sendable () async -> Bool) async throws -> Data {
        guard await allowDispatch() else { throw Failure.invalidScope }
        try Task.checkCancellation()
        let data: Data
        if let certificate {
            let seconds = switch request.url?.lastPathComponent {
            case "image-workspace": 34
            case "renew", "usage": 10
            default: 18
            }
            data = try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask {
                    try await ManagedPinnedGateway.response(
                        to: request, leaf: certificate, authority: certificateAuthority ?? certificate,
                        limit: Self.responseLimit, allowDispatch: { await allowDispatch() && Date() < expiresAt }
                    )
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(seconds))
                    throw Failure.unavailable
                }
                defer { group.cancelAll() }
                guard let result = try await group.next() else { throw Failure.unavailable }
                return result
            }
        } else {
            data = try await load(request)
        }
        try Task.checkCancellation()
        guard Date() < expiresAt, await allowDispatch() else { throw Failure.invalidScope }
        return data
    }

    private func load(_ request: URLRequest) async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.connectionProxyDictionary = [:]
        let timeout: TimeInterval = request.url?.lastPathComponent == "image-workspace" ? 34 : 18
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: configuration, delegate: ManagedScreenshotTransport(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse, response.url == request.url else { throw Failure.unavailable }
        let mayBeUnanswered = response.statusCode == 502 && request.url?.lastPathComponent == "follow-up"
        let limit = mayBeUnanswered ? Self.followUpErrorLimit : Self.responseLimit
        guard response.mimeType == "application/json", response.expectedContentLength <= limit else {
            throw mayBeUnanswered ? Failure.httpStatus(502) : Failure.unavailable
        }
        guard response.statusCode == 200 || mayBeUnanswered else { throw Failure.httpStatus(response.statusCode) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw mayBeUnanswered ? Failure.httpStatus(502) : Failure.invalidResult }
            data.append(byte)
        }
        if mayBeUnanswered { throw Self.followUpFailure(from: data) }
        return data
    }

    static func workspace(from data: Data, for id: UUID, mode: Mode = .fixture,
                          inputScope: InputScope = .practice) throws -> (Workspace, [OfflineReply]) {
        let flexible = inputScope != .practice
        var expected: Set<String> = ["request_id", "mode", "candidates", "understanding", "draft", "follow_up"]
        var replyFields: Set<String> = ["strategy", "text", "tradeoff"]
        if flexible {
            expected.insert("interpretations")
            replyFields.insert("possible_reaction")
        }
        if inputScope == .confirmedImage { expected.insert("image_excerpt") }
        guard data.count <= responseLimit,
              let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(body.keys) == expected,
              let identifier = body["request_id"] as? String, UUID(uuidString: identifier) == id,
              body["mode"] as? String == mode.rawValue, let candidates = body["candidates"] as? [[String: String]]
        else { throw Failure.invalidResult }
        if inputScope == .confirmedImage {
            guard let excerpt = body["image_excerpt"] as? String,
                  Self.acceptsText(excerpt, limit: InputScope.maxExcerptBytes) else { throw Failure.invalidResult }
        }
        let replies = try candidates.map { candidate in
            guard Set(candidate.keys) == replyFields,
                  let strategy = candidate["strategy"], let text = candidate["text"],
                  let tradeoff = candidate["tradeoff"] else { throw Failure.invalidResult }
            return OfflineReply(strategy: strategy, text: text, tradeoff: tradeoff)
        }
        guard OfflineReply.isValidModelChoices(replies, allowedCount: flexible ? 2...5 : 2...2)
        else { throw Failure.invalidResult }
        if flexible {
            guard let interpretations = body["interpretations"] as? [[String: String]],
                  (1...4).contains(interpretations.count),
                  interpretations.allSatisfy({ item in
                      Set(item.keys) == ["title", "reading", "basis", "uncertainty"]
                          && item.values.allSatisfy { acceptsText($0, limit: 1_500) }
                  }),
                  candidates.allSatisfy({ candidate in
                      candidate["possible_reaction"].map { acceptsText($0, limit: 600) } == true
                  }) else { throw Failure.invalidResult }
        }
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
        case followUpUnanswered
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
              let method = request.httpMethod, ["GET", "POST"].contains(method),
              (method == "GET") == (request.httpBody == nil),
              url.query == nil, url.fragment == nil else { throw Failure.unavailable }
        let body = request.httpBody ?? Data()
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
            var lines = ["\(method) \(url.path) HTTP/1.1", "Host: \(host):\(port.rawValue)",
                         "Authorization: \(authentication)", "Connection: close"]
            if method == "POST" {
                lines += ["Content-Type: application/json", "Content-Length: \(body.count)"]
            }
            lines += ["", ""]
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
                if complete {
                    return try decodeResponse(received, limit: limit, followUp: url.lastPathComponent == "follow-up")
                }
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

    static func decodeResponse(_ data: Data, limit: Int, followUp: Bool = false) throws -> Data {
        guard let boundary = data.range(of: Data("\r\n\r\n".utf8)), boundary.lowerBound <= maximumHeaderBytes,
              let header = String(data: data[..<boundary.lowerBound], encoding: .ascii) else { throw Failure.invalidResult }
        let lines = header.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { throw Failure.invalidResult }
        let statusFields = statusLine.split(separator: " ", maxSplits: 2)
        guard statusFields.count >= 2, statusFields[0] == "HTTP/1.1", statusFields[1].count == 3,
              let status = Int(statusFields[1]) else { throw Failure.invalidResult }
        let mayBeUnanswered = status == 502 && followUp
        guard status == 200 || mayBeUnanswered else { throw Failure.httpStatus(status) }
        let fields = lines.dropFirst().map { $0.split(separator: ":", maxSplits: 1).map(String.init) }
        let invalidBody: Failure = mayBeUnanswered ? .httpStatus(502) : .invalidResult
        guard !fields.contains(where: { $0.first?.lowercased() == "transfer-encoding" }) else { throw invalidBody }
        let contentLength = fields.filter { $0.first?.lowercased() == "content-length" }
        let contentType = fields.filter { $0.first?.lowercased() == "content-type" }
        let body = data[boundary.upperBound...]
        let bodyLimit = mayBeUnanswered ? min(limit, ManagedScreenshotSession.followUpErrorLimit) : limit
        guard contentLength.count == 1, contentLength[0].count == 2,
              Int(contentLength[0][1].trimmingCharacters(in: .whitespaces)) == body.count,
              body.count <= bodyLimit, contentType.count == 1, contentType[0].count == 2,
              contentType[0][1].trimmingCharacters(in: .whitespaces).lowercased() == "application/json"
        else { throw invalidBody }
        if mayBeUnanswered { throw ManagedScreenshotSession.followUpFailure(from: Data(body)) }
        return Data(body)
    }
}
#endif
