#if DEBUG || SWIFT_PACKAGE
import CoreFoundation
import Foundation
import Network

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
        let memoryReview: Bool
        let memoryReply: Bool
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

    private struct Configuration: Codable, Equatable, Sendable {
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
        let memoryReview: Bool?
        let memoryReply: Bool?

        func refreshed(token: String, expiry: Date, sequence: Int?, revision: UUID) -> Self {
            var updated = self
            updated.token = token
            updated.revision = revision
            updated.expiresAt = expiry
            updated.renewalSequence = sequence
            return updated
        }

        func isRefresh(of prior: Self, at now: Date, sequence: Int?) -> Bool {
            guard revision != prior.revision, token != prior.token, token != prior.renewalToken,
                  now < expiresAt, expiresAt <= now.addingTimeInterval(900),
                  prior.renewalExpiresAt.map({ expiresAt <= $0 }) ?? true else { return false }
            return self == prior.refreshed(token: token, expiry: expiresAt, sequence: sequence, revision: revision)
        }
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
    private static let memoryReplyResponseLimit = 32_768
    private static let enrollmentName = "replykit-managed-test.json"

    init?(origin: String, token: String, revision: UUID = UUID(), expiresAt: Date,
          certificate: Data? = nil, certificateAuthority: Data? = nil, mode: Mode = .fixture,
          inputScope: InputScope = .practice, memoryReview: Bool = false, memoryReply: Bool = false,
          allowLoopback: Bool, now: Date) {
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
        let canReview = memoryReview && mode == .live && inputScope != .practice
            && certificate != nil && IPv4Address(host) != nil
        authorization = .init(revision: revision, mode: mode, inputScope: inputScope,
                              memoryReview: canReview, memoryReply: canReview && memoryReply)
        self.expiresAt = expiresAt
        self.certificate = certificate
        self.certificateAuthority = certificateAuthority
    }

    static func remembersManagedPath(in directory: URL = .applicationSupportDirectory) -> Bool {
        FileManager.default.fileExists(atPath: directory.appending(path: "replykit-prefers-managed").path)
    }

    static func enrollmentFile(in privateDirectory: URL, sharedContainer: URL?) throws -> URL {
        guard let sharedContainer else { return privateDirectory.appending(path: enrollmentName) }
        let shared = sharedContainer.appending(path: "ReplyKitManagedEnrollment", directoryHint: .isDirectory)
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: shared.path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return privateDirectory.appending(path: enrollmentName)
        }
        guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw Failure.invalidScope }
        return shared.appending(path: enrollmentName)
    }

    private static func enrollmentFile(in directory: URL?) throws -> URL {
        if let directory { return directory.appending(path: enrollmentName) }
        #if DEBUG && os(iOS) && !targetEnvironment(simulator) && !SWIFT_PACKAGE
        guard let shared = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.local.communication.spike.people")
        else { throw Failure.invalidScope }
        return try enrollmentFile(in: .cachesDirectory, sharedContainer: shared)
        #else
        return URL.cachesDirectory.appending(path: enrollmentName)
        #endif
    }

    static func provisioned(at now: Date, in directory: URL? = nil,
                            rememberIn preferenceDirectory: URL = .applicationSupportDirectory) -> Self? {
        #if targetEnvironment(simulator)
        let simulator = true
        #else
        let simulator = false
        #endif
        guard let file = try? enrollmentFile(in: directory), let (before, fixture) = try? readConfiguration(file)
        else { return nil }
        let expired = fixture.expiresAt <= now
        let session = Self(origin: fixture.origin, token: fixture.token, revision: fixture.revision,
                           expiresAt: fixture.expiresAt, certificate: fixture.certificate,
                           certificateAuthority: fixture.certificateAuthority, mode: fixture.mode ?? .fixture,
                           inputScope: fixture.inputScope ?? .practice, memoryReview: fixture.memoryReview == true,
                           memoryReply: fixture.memoryReply == true,
                           allowLoopback: simulator,
                           now: expired ? fixture.expiresAt.addingTimeInterval(-1) : now)
        if let session, session.authorization.inputScope != .practice, !remembersManagedPath(in: preferenceDirectory) {
            try? FileManager.default.createDirectory(at: preferenceDirectory, withIntermediateDirectories: true)
            try? Data().write(to: preferenceDirectory.appending(path: "replykit-prefers-managed"), options: .atomic)
        }
        if expired {
            if renewal(fixture, at: now) == nil {
                try? coordinateEnrollment(file) {
                    guard (try? readConfiguration(file).0) == before else { return }
                    try FileManager.default.removeItem(at: file)
                }
            }
            return nil
        }
        return session
    }

    private static func readConfiguration(_ file: URL) throws -> (Data, Configuration) {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw Failure.invalidScope }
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
                                   mode: .live, inputScope: scope, memoryReview: fixture.memoryReview == true,
                                   memoryReply: fixture.memoryReply == true,
                                   allowLoopback: false, now: now) else { return nil }
        return Renewal(transport: transport, enrollmentExpiry: enrollmentExpiry, sequence: sequence)
    }

    static func renewalRequest(at now: Date, in directory: URL? = nil) throws -> URLRequest {
        let file = try enrollmentFile(in: directory)
        let (_, config) = try readConfiguration(file)
        guard let renewal = renewal(config, at: now) else { throw Failure.invalidScope }
        return try renewal.request()
    }

    static func shouldRenewOnShare(at now: Date, in directory: URL? = nil) -> Bool {
        guard let file = try? enrollmentFile(in: directory), let (_, config) = try? readConfiguration(file),
              config.expiresAt < now.addingTimeInterval(ManualSnapshot.lifetime) else { return false }
        return renewal(config, at: now)?.sequence != nil
    }

    typealias RenewalExchange = @Sendable (Self, URLRequest, @escaping @Sendable () async -> Bool) async throws -> Data

    static func renew(in directory: URL? = nil,
                      exchange: RenewalExchange = { session, request, authorize in
                          try await session.send(request, allowDispatch: authorize)
                      }) async throws {
        let file = try enrollmentFile(in: directory)
        let (before, config) = try readConfiguration(file)
        guard let renewal = renewal(config, at: Date()) else { throw Failure.invalidScope }
        let sequence = renewal.sequence
        let data: Data
        do {
            data = try await exchange(renewal.transport, renewal.request()) {
                guard (try? enrollmentFile(in: directory)) == file,
                      let (currentBytes, current) = try? readConfiguration(file) else { return false }
                return currentBytes == before || current.isRefresh(of: config, at: Date(), sequence: sequence)
            }
        } catch Failure.httpStatus(409) {
            if sequence == nil {
                try coordinateEnrollment(file) {
                    guard (try? enrollmentFile(in: directory)) == file,
                          (try? readConfiguration(file).0) == before else { return }
                    var retry = config
                    retry.revision = UUID()
                    try writeConfiguration(retry, to: file)
                }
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
                   allowLoopback: false, now: Date()) != nil else { throw Failure.invalidResult }
        try coordinateEnrollment(file) {
            guard (try? enrollmentFile(in: directory)) == file else { throw Failure.invalidScope }
            let (currentBytes, current) = try readConfiguration(file)
            if currentBytes == before {
                try writeConfiguration(config.refreshed(token: token, expiry: expiry, sequence: sequence, revision: UUID()), to: file)
                return
            }
            guard current.revision != config.revision,
                  current == config.refreshed(token: token, expiry: expiry, sequence: sequence, revision: current.revision)
            else { throw Failure.invalidResult }
        }
    }

    private static func coordinateEnrollment(_ file: URL, operation: () throws -> Void) throws {
        var coordinationError: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator().coordinate(writingItemAt: file, options: [], error: &coordinationError) { _ in
            result = Result(catching: operation)
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw Failure.unavailable }
        try result.get()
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

    private func request(to endpoint: URL, body: Data? = nil) -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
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

    #if REPLYKIT_CONTAINING_APP || SWIFT_PACKAGE
    struct ModelOption: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
    }

    struct MemoryReplyCandidate: Equatable, Sendable {
        let strategy: String
        let text: String
        let tradeoff: String
        let possibleReaction: String
    }

    private static let modelIDs: Set<String> = ["openai/gpt-5.4-mini-20260317", "openai/gpt-5.4-nano-20260317"]

    func matchesMemoryReviewAuthority(_ other: Self) -> Bool {
        authorization.memoryReview && authorization == other.authorization
            && endpoint.absoluteString == other.endpoint.absoluteString && token == other.token
            && certificate == other.certificate && certificateAuthority == other.certificateAuthority
            && expiresAt == other.expiresAt
    }

    static func supportsMemoryReviewRenewal(at now: Date, in directory: URL? = nil) -> Bool {
        renewalAuthorization(at: now, in: directory)?.memoryReview == true
    }

    static func supportsMemoryReplyRenewal(at now: Date, in directory: URL? = nil) -> Bool {
        renewalAuthorization(at: now, in: directory)?.memoryReply == true
    }

    private static func renewalAuthorization(at now: Date, in directory: URL?) -> Authorization? {
        guard let file = try? enrollmentFile(in: directory), let (_, config) = try? readConfiguration(file)
        else { return nil }
        return renewal(config, at: now)?.transport.authorization
    }

    func modelsRequest(at now: Date) throws -> URLRequest {
        guard authorization.memoryReview, now < expiresAt else { throw Failure.invalidScope }
        return request(to: endpoint.deletingLastPathComponent().appending(path: "models"))
    }

    func availableModels(allowDispatch: @escaping @Sendable () async -> Bool) async throws -> [ModelOption] {
        let request = try modelsRequest(at: Date())
        return try Self.modelOptions(from: await send(request, allowDispatch: allowDispatch))
    }

    static func modelOptions(from data: Data) throws -> [ModelOption] {
        guard data.count <= responseLimit,
              let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              Set(body.keys) == ["models"], let models = body["models"] as? [[String: String]],
              models.count <= modelIDs.count else { throw Failure.invalidResult }
        var seen: Set<String> = []
        return try models.map { model in
            guard Set(model.keys) == ["id", "title"], let id = model["id"], modelIDs.contains(id), seen.insert(id).inserted,
                  let title = model["title"], isBoundedOutput(title, limit: 120) else { throw Failure.invalidResult }
            return ModelOption(id: id, title: title)
        }
    }

    static func validateMemoryReviewSources(_ sources: [PersonMemoryReviewInput.Source]) throws {
        _ = try memoryReviewLines(sources)
    }

    private static func memoryReviewLines(_ sources: [PersonMemoryReviewInput.Source]) throws -> [String] {
        guard sources.count <= 160, sources.reduce(0, { $0 + $1.text.utf8.count }) <= 6_000 else {
            throw PersonMemoryReviewInput.Failure.inputTooLarge
        }
        let lines = PersonMemoryReviewInput.numberedLines(in: sources).map(\.text)
        guard lines.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw PersonMemoryReviewInput.Failure.emptyEvidence
        }
        guard lines.allSatisfy({ $0.unicodeScalars.allSatisfy { $0.properties.generalCategory != .control } }) else {
            throw Failure.invalidScope
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard lines.count <= 160, try encoder.encode(lines).count <= 6_000 else {
            throw PersonMemoryReviewInput.Failure.inputTooLarge
        }
        return lines
    }

    func memoryReviewRequest(id: UUID, sources: [PersonMemoryReviewInput.Source], modelID: String? = nil, at now: Date) throws -> URLRequest {
        guard authorization.memoryReview else { throw Failure.invalidScope }
        return try memoryRequest("memory-review", id: id, sources: sources, modelID: modelID, at: now)
    }

    func memoryReplyRequest(id: UUID, sources: [PersonMemoryReviewInput.Source], modelID: String,
                            replyLanguage: ReplyLanguage, at now: Date) throws -> URLRequest {
        guard authorization.memoryReply else { throw Failure.invalidScope }
        return try memoryRequest("memory-reply", id: id, sources: sources, modelID: modelID, replyLanguage: replyLanguage, at: now)
    }

    private func memoryRequest(_ route: String, id: UUID, sources: [PersonMemoryReviewInput.Source], modelID: String?,
                               replyLanguage: ReplyLanguage? = nil, at now: Date) throws -> URLRequest {
        guard now < expiresAt, id.uuid.6 >> 4 == 4, id.uuid.8 & 0xc0 == 0x80,
              modelID.map(Self.modelIDs.contains) ?? true else {
            throw Failure.invalidScope
        }
        struct Body: Encodable {
            enum CodingKeys: String, CodingKey { case requestID = "request_id", lines, modelID = "model_id", language = "reply_language" }

            let requestID: String
            let lines: [String]
            let modelID: String?
            let language: String?
        }
        let lines = try Self.memoryReviewLines(sources)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try encoder.encode(Body(requestID: id.uuidString.lowercased(), lines: lines,
                                           modelID: modelID, language: replyLanguage?.rawValue))
        return request(to: endpoint.deletingLastPathComponent().appending(path: route), body: body)
    }

    func memoryReview(id: UUID, sources: [PersonMemoryReviewInput.Source], modelID: String? = nil,
                      allowDispatch: @escaping @Sendable () async -> Bool)
        async throws -> PersonMemoryReviewOutput {
        let request = try memoryReviewRequest(id: id, sources: sources, modelID: modelID, at: Date())
        let data = try await send(request, allowDispatch: allowDispatch)
        return try Self.memoryReviewOutput(from: data, for: id, sources: sources, modelID: modelID)
    }

    static func memoryReviewOutput(from data: Data, for id: UUID, sources: [PersonMemoryReviewInput.Source], modelID: String? = nil)
        throws -> PersonMemoryReviewOutput {
        let value = try memoryResponse(from: data, for: id, modelID: modelID, field: "findings", limit: responseLimit)
        guard let findings = value as? [[String: Any]], findings.count <= 3 else { throw Failure.invalidResult }
        let analyzed = modelID != nil
        let expected: Set<String> = analyzed ? ["topic", "line_ids", "reading", "uncertainty"] : ["topic", "line_ids"]
        var topics: Set<PersonMemoryReviewOutput.Topic> = []
        var citedLines: Set<Int> = []
        let candidates = try findings.map { finding in
            guard Set(finding.keys) == expected,
                  let name = finding["topic"] as? String, let topic = PersonMemoryReviewOutput.Topic(rawValue: name),
                  topics.insert(topic).inserted, let numbers = finding["line_ids"] as? [NSNumber],
                  numbers.allSatisfy({ number in
                      CFGetTypeID(number) != CFBooleanGetTypeID() && "csilqCSILQ".contains(String(cString: number.objCType))
                  }) else { throw Failure.invalidResult }
            let lines = numbers.map(\.intValue)
            var interpretation: PersonMemoryReviewOutput.Interpretation?
            if analyzed {
                guard let reading = finding["reading"] as? String, isBoundedOutput(reading, limit: 640),
                      let uncertainty = finding["uncertainty"] as? String, isBoundedOutput(uncertainty, limit: 480),
                      lines.allSatisfy({ citedLines.insert($0).inserted }) else { throw Failure.invalidResult }
                interpretation = .init(reading: reading, uncertainty: uncertainty)
            }
            return PersonMemoryReviewOutput.Candidate(topic: topic, lineIDs: lines, interpretation: interpretation)
        }
        guard let output = PersonMemoryReviewOutput(validating: candidates, against: sources) else { throw Failure.invalidResult }
        return output
    }

    func memoryReply(id: UUID, sources: [PersonMemoryReviewInput.Source], modelID: String, replyLanguage: ReplyLanguage,
                     allowDispatch: @escaping @Sendable () async -> Bool) async throws -> [MemoryReplyCandidate] {
        let request = try memoryReplyRequest(id: id, sources: sources, modelID: modelID, replyLanguage: replyLanguage, at: Date())
        let data = try await send(request, allowDispatch: allowDispatch)
        return try Self.memoryReplyOutput(from: data, for: id, modelID: modelID)
    }

    static func memoryReplyOutput(from data: Data, for id: UUID, modelID: String) throws -> [MemoryReplyCandidate] {
        let value = try memoryResponse(from: data, for: id, modelID: modelID, field: "candidates", limit: memoryReplyResponseLimit)
        guard let candidates = value as? [[String: String]], (2...5).contains(candidates.count) else { throw Failure.invalidResult }
        let replies = try candidates.map { candidate in
            guard Set(candidate.keys) == ["strategy", "text", "tradeoff", "possible_reaction"],
                  let strategy = candidate["strategy"], isBoundedOutput(strategy, limit: 120),
                  let text = candidate["text"], isBoundedOutput(text, limit: 1500, allowLineBreaks: true),
                  let tradeoff = candidate["tradeoff"], isBoundedOutput(tradeoff, limit: 600),
                  let reaction = candidate["possible_reaction"], isBoundedOutput(reaction, limit: 600) else {
                throw Failure.invalidResult
            }
            return MemoryReplyCandidate(strategy: strategy, text: text, tradeoff: tradeoff, possibleReaction: reaction)
        }
        guard OfflineReply.isValidModelChoices(replies.map { .init(strategy: $0.strategy, text: $0.text, tradeoff: $0.tradeoff) },
                                               allowedCount: 2...5) else { throw Failure.invalidResult }
        return replies
    }

    private static func memoryResponse(from data: Data, for id: UUID, modelID: String?, field: String, limit: Int) throws -> Any {
        var expected: Set<String> = ["request_id", "mode", field]
        if modelID != nil { expected.insert("model_id") }
        guard data.count <= limit, modelID.map(modelIDs.contains) ?? true,
              let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], Set(body.keys) == expected,
              body["request_id"] as? String == id.uuidString.lowercased(), body["mode"] as? String == Mode.live.rawValue,
              body["model_id"] as? String == modelID, let value = body[field] else { throw Failure.invalidResult }
        return value
    }

    private static func isBoundedOutput(_ value: String, limit: Int, allowLineBreaks: Bool = false) -> Bool {
        value.utf8.count <= limit && value.unicodeScalars.contains { !$0.properties.isWhitespace }
            && value.unicodeScalars.allSatisfy { $0.properties.generalCategory != .control || (allowLineBreaks && $0.value == 10) }
    }
    #endif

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
        guard await allowDispatch(), Date() < expiresAt else { throw Failure.invalidScope }
        try Task.checkCancellation()
        let data: Data
        if let certificate {
            let seconds = switch request.url?.lastPathComponent {
            case "image-workspace", "memory-review", "memory-reply", "models": 34
            case "renew", "usage": 10
            default: 18
            }
            data = try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask {
                    try await ManagedPinnedGateway.response(
                        to: request, leaf: certificate, authority: certificateAuthority ?? certificate,
                        limit: request.url?.lastPathComponent == "memory-reply" ? Self.memoryReplyResponseLimit : Self.responseLimit,
                        allowDispatch: { await allowDispatch() && Date() < expiresAt }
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
        guard Date() < expiresAt, await allowDispatch(), Date() < expiresAt else { throw Failure.invalidScope }
        try Task.checkCancellation()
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
    private typealias Failure = ManagedScreenshotSession.Failure

    static func response(to request: URLRequest, leaf: Data, authority: Data, limit: Int,
                         allowDispatch: @Sendable () async -> Bool) async throws -> Data {
        do {
            let response = try await PinnedLocalHTTP.exchange(to: request, leaf: leaf, authority: authority,
                                                              limit: limit, allowDispatch: allowDispatch)
            return try decodeResponse(response, limit: limit, followUp: request.url?.lastPathComponent == "follow-up")
        } catch PinnedLocalHTTP.Failure.invalidRequest {
            throw Failure.unavailable
        } catch PinnedLocalHTTP.Failure.dispatchDenied {
            throw Failure.invalidScope
        } catch PinnedLocalHTTP.Failure.invalidResponse {
            throw Failure.invalidResult
        }
    }

    static func decodeResponse(_ data: Data, limit: Int, followUp: Bool = false) throws -> Data {
        guard let response = PinnedLocalHTTP.Response(data) else { throw Failure.invalidResult }
        return try decodeResponse(response, limit: limit, followUp: followUp)
    }

    private static func decodeResponse(_ response: PinnedLocalHTTP.Response, limit: Int,
                                       followUp: Bool) throws -> Data {
        let status = response.status
        let mayBeUnanswered = status == 502 && followUp
        guard status == 200 || mayBeUnanswered else { throw Failure.httpStatus(status) }
        let bodyLimit = mayBeUnanswered ? min(limit, ManagedScreenshotSession.followUpErrorLimit) : limit
        guard let body = response.jsonBody(upTo: bodyLimit) else {
            throw mayBeUnanswered ? Failure.httpStatus(502) : Failure.invalidResult
        }
        if mayBeUnanswered { throw ManagedScreenshotSession.followUpFailure(from: body) }
        return body
    }
}
#endif
