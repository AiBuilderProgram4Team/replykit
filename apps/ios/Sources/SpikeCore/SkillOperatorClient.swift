#if DEBUG || SWIFT_PACKAGE
import CryptoKit
import Foundation
import Security

struct SkillOperatorClient: Sendable {
    static let archiveLimit = 135_168
    static let pairingFilename = "replykit-skill-pairing.json"
    private static let responseLimit = 135_168
    private static let pairingLimit = 16_384
    private static let timeout: TimeInterval = 10
    private static let identityKey = SymmetricKey(size: .bits256)

    enum Failure: Error {
        case invalidArchive
        case invalidResponse
        case pairingUnavailable
    }

    enum Permission: String, Decodable, Sendable {
        case selectedContext = "selected_context"
        case scopedMemory = "scoped_memory"
        case personalPreferences = "personal_preferences"
        case scopedOutcomes = "scoped_outcomes"
    }

    enum Capability: String, Decodable, Sendable {
        case reply, understand, review
    }

    struct Pin: Hashable, Decodable, Sendable {
        let name: String
        let version: String
        let digest: String

        var isValid: Bool {
            name.utf8.count <= 64 && name.matchesEntire("[a-z0-9]+(-[a-z0-9]+)*")
                && SkillOperatorClient.isVersion(version)
                && digest.matchesEntire("[a-f0-9]{64}")
        }
    }

    struct Package: Decodable, Sendable {
        let pin: Pin
        let source: String
        let sourceRevision: String
        let license: String
        let permissions: [Permission]
        let capabilities: [Capability]
        let contextRequirements: [Permission]
        let dependencies: [Pin]

        private enum CodingKeys: String, CodingKey {
            case pin, source, license, permissions, capabilities, dependencies
            case sourceRevision = "source_revision"
            case contextRequirements = "context_requirements"
        }

        var isValid: Bool {
            pin.isValid
                && source.unicodeScalars.count <= 2048 && source.hasVisibleText
                && sourceRevision.matchesEntire("[a-f0-9]{40}([a-f0-9]{24})?")
                && license.unicodeScalars.count <= 128 && license.hasVisibleText
                && SkillOperatorClient.validTraits(permissions, capabilities)
                && Set(contextRequirements).count == contextRequirements.count
                && Set(contextRequirements).isSubset(of: permissions)
                && dependencies.count <= 16 && dependencies.allSatisfy(\.isValid)
                && Set(dependencies.map(\.name)).count == dependencies.count
        }
    }

    struct InstalledPackage: Decodable, Sendable {
        let pin: Pin
        let permissions: [Permission]
        let capabilities: [Capability]

        var isValid: Bool {
            pin.isValid && SkillOperatorClient.validTraits(permissions, capabilities)
        }
    }

    struct Changes: Sendable {
        let added: [String]
        let removed: [String]

        fileprivate init(previous: [String], proposed: [String]) {
            added = Set(proposed).subtracting(previous).sorted()
            removed = Set(previous).subtracting(proposed).sorted()
        }
    }

    struct Review: Decodable, Sendable {
        let reviewID: UUID
        let archiveDigest: String
        let package: Package
        let guidance: String
        let previousVersion: String?
        let previousPackage: InstalledPackage?
        fileprivate var pairingDigest: SHA256.Digest?

        var permissionChanges: Changes? {
            previousPackage.map {
                Changes(previous: $0.permissions.map(\.rawValue), proposed: package.permissions.map(\.rawValue))
            }
        }

        var capabilityChanges: Changes? {
            previousPackage.map {
                Changes(previous: $0.capabilities.map(\.rawValue), proposed: package.capabilities.map(\.rawValue))
            }
        }

        fileprivate var isValidInstalledBaseline: Bool {
            guard let previousPackage else { return previousVersion == nil }
            guard previousPackage.isValid, previousVersion == previousPackage.pin.version,
                  previousPackage.pin.name == package.pin.name,
                  Set(package.permissions).isSubset(of: previousPackage.permissions) else { return false }
            if previousPackage.pin.version == package.pin.version {
                return previousPackage.pin == package.pin
                    && Set(previousPackage.permissions) == Set(package.permissions)
                    && Set(previousPackage.capabilities) == Set(package.capabilities)
            }
            return true
        }

        private enum CodingKeys: String, CodingKey {
            case reviewID = "review_id"
            case archiveDigest = "archive_digest"
            case previousVersion = "previous_version"
            case previousPackage = "previous_package"
            case package, guidance
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            reviewID = try values.decode(UUID.self, forKey: .reviewID)
            archiveDigest = try values.decode(String.self, forKey: .archiveDigest)
            package = try values.decode(Package.self, forKey: .package)
            guidance = try values.decode(String.self, forKey: .guidance)
            previousVersion = try values.decode(String?.self, forKey: .previousVersion)
            previousPackage = try values.decodeIfPresent(InstalledPackage.self, forKey: .previousPackage)
        }
    }

    struct Installation: Decodable, Sendable {
        let generation: UUID
        let pins: [Pin]
    }

    private struct InstallationRequest: Encodable {
        let review_id: String
        let archive_digest: String
    }

    private struct Pairing: Sendable {
        let file: URL
        let digest: SHA256.Digest
        let certificate: Data
        let authority: Data
        let issuedAt: Date
        let expiresAt: Date
    }

    private let endpoint: URL
    private let bearer: String
    private let pairing: Pairing?

    var usesPrivatePairing: Bool { pairing != nil }
    var identity: Data? {
        pairing.map { Data(HMAC<SHA256>.authenticationCode(for: Data($0.digest), using: Self.identityKey)) }
    }

    #if SWIFT_PACKAGE || targetEnvironment(simulator)
    init?(environment: [String: String]) {
        guard let value = environment["REPLYKIT_SKILL_OPERATOR_PORT"],
              value.matchesEntire("[0-9]{1,5}"),
              let port = UInt16(value), port > 0,
              let token = environment["REPLYKIT_SKILL_OPERATOR_TOKEN"],
              token.matchesEntire("[A-Za-z0-9_-]{32,256}"),
              let endpoint = URL(string: "http://127.0.0.1:\(port)/v1/local-skills") else { return nil }
        self.endpoint = endpoint
        bearer = token
        pairing = nil
    }
    #endif

    private init(endpoint: URL, bearer: String, pairing: Pairing) {
        self.endpoint = endpoint
        self.bearer = bearer
        self.pairing = pairing
    }

    static func paired(at file: URL, now: Date = Date()) -> Self? {
        let keys: Set<String> = ["origin", "token", "certificate", "certificateAuthority", "issuedAt", "expiresAt"]
        guard let bytes = try? readPairing(file),
              let fields = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: String],
              Set(fields.keys) == keys, bytes.filter({ $0 == 0x2C }).count == keys.count - 1,
              let origin = fields["origin"], let endpoint = privateEndpoint(origin),
              let token = fields["token"], token.matchesEntire("[A-Za-z0-9_-]{32,256}"),
              let certificate = fields["certificate"].flatMap(certificateDER),
              let authority = fields["certificateAuthority"].flatMap(certificateDER),
              let issuedAt = fields["issuedAt"].flatMap(pairingDate),
              let expiresAt = fields["expiresAt"].flatMap(pairingDate),
              (60...900).contains(expiresAt.timeIntervalSince(issuedAt)), issuedAt <= now, now < expiresAt
        else { return nil }
        let pairing = Pairing(file: file, digest: SHA256.hash(data: bytes), certificate: certificate,
                              authority: authority, issuedAt: issuedAt, expiresAt: expiresAt)
        return Self(endpoint: endpoint, bearer: token, pairing: pairing)
    }

    func authorizesDispatch(at now: Date) -> Bool {
        guard let pairing else { return true }
        guard pairing.issuedAt <= now, now < pairing.expiresAt,
              let current = try? Self.readPairing(pairing.file) else { return false }
        return SHA256.hash(data: current) == pairing.digest
    }

    private static func privateEndpoint(_ origin: String) -> URL? {
        guard let parts = URLComponents(string: origin),
              parts.scheme == "https", let host = parts.host, let port = parts.port,
              (1...65_535).contains(port), origin == "https://\(host):\(port)" else { return nil }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        guard octets.count == 4, octets.map(String.init).joined(separator: ".") == host,
              octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1]))
                  || (octets[0] == 192 && octets[1] == 168)
        else { return nil }
        return parts.url?.appending(path: "v1/local-skills")
    }

    private static func certificateDER(_ value: String) -> Data? {
        guard let data = Data(base64Encoded: value), (1...4_096).contains(data.count),
              data.base64EncodedString() == value,
              SecCertificateCreateWithData(nil, data as CFData) != nil else { return nil }
        return data
    }

    private static func pairingDate(_ value: String) -> Date? {
        guard value.matchesEntire("[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z") else { return nil }
        return try? Date.ISO8601FormatStyle().parse(value)
    }

    private static func readPairing(_ file: URL) throws -> Data {
        try readBoundedFile(file, limit: pairingLimit, failure: .pairingUnavailable)
    }

    private static func readBoundedFile(_ file: URL, limit: Int, failure: Failure) throws -> Data {
        guard file.isFileURL, !file.path.utf8.contains(0) else { throw failure }
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw failure }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              (metadata.st_mode & S_IFMT) == S_IFREG, (1...Int64(limit)).contains(metadata.st_size)
        else { throw failure }
        var data = Data()
        while let chunk = try handle.read(upToCount: min(16_384, limit + 1 - data.count)), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= limit else { throw failure }
        }
        guard !data.isEmpty else { throw failure }
        return data
    }

    static func readArchive(at file: URL) throws -> Data {
        guard file.isFileURL else { throw Failure.invalidArchive }
        let access = file.startAccessingSecurityScopedResource()
        defer { if access { file.stopAccessingSecurityScopedResource() } }
        return try readBoundedFile(file, limit: archiveLimit, failure: .invalidArchive)
    }

    func review(_ archive: Data) async throws -> Review {
        var review = try await Self.decodeReview(send(reviewRequest(archive)), archive: archive)
        review.pairingDigest = pairing?.digest
        return review
    }

    func install(_ review: Review) async throws -> Installation {
        try await Self.decodeInstallation(send(installRequest(review)), review: review)
    }

    func reviewRequest(_ archive: Data) throws -> URLRequest {
        guard !archive.isEmpty, archive.count <= Self.archiveLimit else { throw Failure.invalidArchive }
        return request("review", type: "application/zip", body: archive)
    }

    func installRequest(_ review: Review) throws -> URLRequest {
        guard review.pairingDigest == pairing?.digest else { throw Failure.pairingUnavailable }
        let body = try JSONEncoder().encode(InstallationRequest(
            review_id: review.reviewID.uuidString.lowercased(), archive_digest: review.archiveDigest
        ))
        return request("install", type: "application/json", body: body)
    }

    static func decodeReview(_ data: Data, archive: Data) throws -> Review {
        guard data.count <= responseLimit else { throw Failure.invalidResponse }
        let review = try JSONDecoder().decode(Review.self, from: data)
        let archiveDigest = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        guard review.archiveDigest == archiveDigest, review.package.isValid,
              review.guidance.utf8.count <= 16_384, review.guidance.hasVisibleText,
              review.isValidInstalledBaseline else { throw Failure.invalidResponse }
        return review
    }

    static func decodeInstallation(_ data: Data, review: Review) throws -> Installation {
        guard data.count <= responseLimit else { throw Failure.invalidResponse }
        let installation = try JSONDecoder().decode(Installation.self, from: data)
        guard installation.pins.allSatisfy(\.isValid),
              Set(installation.pins.map(\.name)).count == installation.pins.count,
              installation.pins.contains(review.package.pin) else { throw Failure.invalidResponse }
        return installation
    }

    private static func validTraits(_ permissions: [Permission], _ capabilities: [Capability]) -> Bool {
        Set(permissions).count == permissions.count
            && !capabilities.isEmpty && Set(capabilities).count == capabilities.count
    }

    private static func isVersion(_ version: String) -> Bool {
        version.utf8.count <= 32 && version.matchesEntire("(0|[1-9][0-9]*)(\\.(0|[1-9][0-9]*)){2}")
    }

    private func request(_ path: String, type: String, body: Data) -> URLRequest {
        var request = URLRequest(
            url: endpoint.appending(path: path), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.timeout
        )
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    private func send(_ request: URLRequest) async throws -> Data {
        if let pairing {
            try Task.checkCancellation()
            guard authorizesDispatch(at: Date()) else { throw Failure.pairingUnavailable }
            let response = try await withThrowingTaskGroup(of: PinnedLocalHTTP.Response.self) { group in
                group.addTask {
                    try await PinnedLocalHTTP.exchange(
                        to: request, leaf: pairing.certificate, authority: pairing.authority,
                        limit: Self.responseLimit, allowDispatch: { authorizesDispatch(at: Date()) }
                    )
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(Self.timeout))
                    throw Failure.pairingUnavailable
                }
                defer { group.cancelAll() }
                guard let result = try await group.next() else { throw Failure.pairingUnavailable }
                return result
            }
            try Task.checkCancellation()
            guard authorizesDispatch(at: Date()) else { throw Failure.pairingUnavailable }
            guard response.status == 200, let data = response.jsonBody(upTo: Self.responseLimit) else {
                throw Failure.invalidResponse
            }
            return data
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = Self.timeout
        configuration.timeoutIntervalForResource = Self.timeout
        let session = URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse,
              http.url == request.url, http.statusCode == 200, http.mimeType == "application/json",
              http.expectedContentLength <= Self.responseLimit else { throw Failure.invalidResponse }
        var data = Data()
        for try await byte in bytes {
            guard data.count < Self.responseLimit else { throw Failure.invalidResponse }
            data.append(byte)
        }
        try Task.checkCancellation()
        return data
    }
}

private extension String {
    var hasVisibleText: Bool {
        !trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func matchesEntire(_ pattern: String) -> Bool {
        range(of: "\\A(?:\(pattern))\\z", options: .regularExpression) != nil
    }
}
#endif
