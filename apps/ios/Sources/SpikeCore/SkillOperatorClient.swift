#if DEBUG || SWIFT_PACKAGE
import CryptoKit
import Foundation
import Security

struct SkillOperatorClient: Sendable {
    static let archiveLimit = 135_168
    static let pairingFilename = "replykit-skill-pairing.json"
    private static let responseLimit = 135_168
    private static let catalogResponseLimit = 2_097_152
    private static let errorResponseLimit = 128
    private static let reportResponseLimit = 128
    private static let pairingLimit = 16_384
    private static let timeout: TimeInterval = 10
    private static let identityKey = SymmetricKey(size: .bits256)

    enum Failure: Error {
        case invalidArchive
        case invalidResponse
        case pairingUnavailable
        case skillWithdrawn
        case marketplaceEntryUnavailable
        case marketplaceReportingUnavailable
        case removalReviewStale
        case removalUnavailable
    }

    enum ResponseContext: Equatable {
        case standard, marketplaceReport, removal

        func accepts(_ status: Int) -> Bool {
            switch status {
            case 200, 410: true
            case 401, 403, 409: self != .standard
            case 503: self == .marketplaceReport
            default: false
            }
        }
    }

    enum Permission: String, Decodable, Sendable {
        case selectedContext = "selected_context"
        case scopedMemory = "scoped_memory"
        case personalPreferences = "personal_preferences"
        case scopedOutcomes = "scoped_outcomes"
    }

    enum Capability: String, Codable, Sendable {
        case reply, understand, review
    }

    enum MarketplaceReportReason: String, CaseIterable, Encodable, Sendable {
        case security, privacy, misleading, other
    }

    struct Pin: Hashable, Codable, Sendable {
        let name: String
        let version: String
        let digest: String

        var isValid: Bool {
            name.utf8.count <= 64 && name.matchesEntire("[a-z0-9]+(-[a-z0-9]+)*")
                && SkillOperatorClient.isVersion(version)
                && digest.matchesEntire("[a-f0-9]{64}")
        }
    }

    struct Package: Decodable, Equatable, Sendable {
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

    struct Catalog: Sendable {
        let generation: UUID
        let packages: [Package]
        let rollback: Pin?
        fileprivate var pairingDigest: SHA256.Digest?
    }

    struct MarketplaceEntry: Decodable, Equatable, Sendable {
        let package: Package
        let archiveDigest: String
        fileprivate var authorization: Data?

        private enum CodingKeys: String, CodingKey {
            case package
            case archiveDigest = "archive_digest"
        }
    }

    struct RollbackReview: Sendable {
        let reviewID: UUID
        let generation: UUID
        let current: Package
        let previous: Package
        fileprivate let restoredPins: Set<Pin>
        fileprivate let pairingDigest: SHA256.Digest?

        var permissionChanges: Changes {
            Changes(previous: current.permissions.map(\.rawValue), proposed: previous.permissions.map(\.rawValue))
        }

        var capabilityChanges: Changes {
            Changes(previous: current.capabilities.map(\.rawValue), proposed: previous.capabilities.map(\.rawValue))
        }
    }

    struct RemovalReview: Sendable {
        let reviewID: UUID
        let generation: UUID
        let current: Package
        fileprivate let remainingPackages: [Package]
        fileprivate let pairingDigest: SHA256.Digest?
    }

    struct ActivationReview: Sendable {
        let reviewID: UUID
        let generation: UUID
        let package: Package
        let action: Capability
        let guidance: String
        fileprivate let pairingDigest: SHA256.Digest?
    }

    struct ActivatedSkill: Equatable, Sendable {
        let pin: Pin
        let action: Capability
        let guidance: String
        let expiresAt: Date
        fileprivate let activationID: UUID
        fileprivate let generation: UUID
        fileprivate let requestedAt: Date
        fileprivate let pairingDigest: SHA256.Digest?

        func isCurrent(at now: Date) -> Bool { requestedAt <= now && now < expiresAt }

        func isInstalled(in catalog: Catalog) -> Bool {
            generation == catalog.generation && pairingDigest == catalog.pairingDigest
                && catalog.packages.contains(where: { $0.pin == pin && $0.capabilities.contains(action) })
        }
    }

    private struct InstallationRequest: Encodable {
        let review_id: String
        let archive_digest: String
    }

    private struct CatalogResponse: Decodable {
        let generation: String
        let packages: [Package]
        let rollback: Pin?
    }

    private struct MarketplaceResponse: Decodable {
        let entries: [MarketplaceEntry]
    }

    private struct MarketplaceReviewRequest: Encodable {
        let pin: Pin
        let archive_digest: String
    }

    private struct MarketplaceReportRequest: Encodable {
        let pin: Pin
        let archive_digest: String
        let reason: MarketplaceReportReason
    }

    private struct RollbackReviewResponse: Decodable {
        let review_id: String
        let generation: String
        let current: Package
        let previous: Package
    }

    private struct RemovalReviewRequest: Encodable {
        let generation: String
        let pin: Pin
    }

    private struct RemovalReviewResponse: Decodable {
        let review_id: String
        let generation: String
        let current: Package
    }

    private struct InstallationChangeResponse: Decodable {
        let generation: String
        let pins: [Pin]
    }

    private struct ActivationReviewRequest: Encodable {
        let generation: String
        let pin: Pin
        let action: Capability
    }

    private struct ActivationReviewResponse: Decodable {
        let review_id: String
        let generation: String
        let package: Package
        let action: Capability
        let guidance: String
    }

    private struct ActivationLeaseResponse: Decodable {
        let activation_id: String
        let generation: String
        let pin: Pin
        let action: Capability
        let expires_in: Int
    }

    private struct DeactivationResponse: Decodable {
        let revoked: Bool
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

    private var marketplaceAuthorization: Data {
        identity ?? Data(HMAC<SHA256>.authenticationCode(
            for: Data("\(endpoint.absoluteString)\n\(bearer)".utf8), using: Self.identityKey
        ))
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

    func installed() async throws -> Catalog {
        var catalog = try await Self.decodeCatalog(send(installedRequest(), limit: Self.catalogResponseLimit))
        catalog.pairingDigest = pairing?.digest
        return catalog
    }

    func marketplace() async throws -> [MarketplaceEntry] {
        try await decodeMarketplace(send(marketplaceRequest(), limit: Self.catalogResponseLimit))
    }

    func reviewMarketplace(_ entry: MarketplaceEntry) async throws -> Review {
        try await decodeMarketplaceReview(send(marketplaceReviewRequest(entry)), entry: entry)
    }

    func reportMarketplace(_ entry: MarketplaceEntry, reason: MarketplaceReportReason) async throws {
        let data = try await send(
            marketplaceReportRequest(entry, reason: reason), limit: Self.reportResponseLimit, context: .marketplaceReport
        )
        _ = try Self.decodeMarketplaceReportReceipt(data)
    }

    func reviewRollback(of catalog: Catalog) async throws -> RollbackReview {
        try await Self.decodeRollbackReview(send(rollbackReviewRequest(catalog)), catalog: catalog)
    }

    func rollback(_ review: RollbackReview) async throws -> Installation {
        try await Self.decodeRollback(send(rollbackRequest(review)), review: review)
    }

    func reviewRemoval(of pin: Pin, in catalog: Catalog) async throws -> RemovalReview {
        try await Self.decodeRemovalReview(send(removalReviewRequest(pin, in: catalog), context: .removal),
                                           catalog: catalog, pin: pin)
    }

    func remove(_ review: RemovalReview) async throws -> Catalog {
        try await Self.decodeRemoval(send(removalRequest(review), context: .removal), review: review)
    }

    func reviewActivation(of pin: Pin, action: Capability, in catalog: Catalog) async throws -> ActivationReview {
        try await Self.decodeActivationReview(send(activationReviewRequest(pin, action: action, catalog: catalog)),
                                              catalog: catalog, pin: pin, action: action)
    }

    func activate(_ review: ActivationReview) async throws -> ActivatedSkill {
        let started = Date()
        let skill = try await Self.decodeActivation(send(activationRequest(review)), review: review,
                                                    at: started, notAfter: pairing?.expiresAt)
        guard skill.isCurrent(at: Date()) else { throw Failure.invalidResponse }
        return skill
    }

    func validateActivation(_ skill: ActivatedSkill) async throws {
        let response = try await send(activationStatusRequest(skill))
        try Self.validateActivationResponse(response, matches: skill, at: Date())
    }

    func deactivate(_ skill: ActivatedSkill) async throws {
        try await Self.decodeDeactivation(send(deactivationRequest(skill)))
    }

    func installedRequest() -> URLRequest {
        request("installed")
    }

    func marketplaceRequest() -> URLRequest {
        request("marketplace")
    }

    func marketplaceReviewRequest(_ entry: MarketplaceEntry, at now: Date = Date()) throws -> URLRequest {
        guard authorizesDispatch(at: now), entry.authorization == marketplaceAuthorization else {
            throw Failure.pairingUnavailable
        }
        let body = try JSONEncoder().encode(MarketplaceReviewRequest(pin: entry.package.pin, archive_digest: entry.archiveDigest))
        return request("marketplace-review", type: "application/json", body: body)
    }

    func marketplaceReportRequest(
        _ entry: MarketplaceEntry, reason: MarketplaceReportReason, at now: Date = Date()
    ) throws -> URLRequest {
        guard authorizesDispatch(at: now), entry.authorization == marketplaceAuthorization else {
            throw Failure.pairingUnavailable
        }
        let body = try JSONEncoder().encode(MarketplaceReportRequest(
            pin: entry.package.pin, archive_digest: entry.archiveDigest, reason: reason
        ))
        return request("marketplace-report", type: "application/json", body: body)
    }

    func rollbackReviewRequest(_ catalog: Catalog) throws -> URLRequest {
        guard catalog.pairingDigest == pairing?.digest else { throw Failure.pairingUnavailable }
        guard catalog.rollback != nil else { throw Failure.invalidResponse }
        let body = try JSONEncoder().encode(["generation": catalog.generation.uuidString.lowercased()])
        return request("rollback-review", type: "application/json", body: body)
    }

    func rollbackRequest(_ review: RollbackReview) throws -> URLRequest {
        guard review.pairingDigest == pairing?.digest else { throw Failure.pairingUnavailable }
        let body = try JSONEncoder().encode([
            "review_id": review.reviewID.uuidString.lowercased(),
            "generation": review.generation.uuidString.lowercased(),
        ])
        return request("rollback", type: "application/json", body: body)
    }

    func removalReviewRequest(_ pin: Pin, in catalog: Catalog, at now: Date = Date()) throws -> URLRequest {
        guard authorizesDispatch(at: now), catalog.pairingDigest == pairing?.digest else {
            throw Failure.pairingUnavailable
        }
        let generation = catalog.generation.uuidString.lowercased()
        guard Self.canonicalUUIDv4(generation) != nil, catalog.packages.contains(where: { $0.pin == pin }) else {
            throw Failure.invalidResponse
        }
        let body = try JSONEncoder().encode(RemovalReviewRequest(generation: generation, pin: pin))
        return request("removal-review", type: "application/json", body: body)
    }

    func removalRequest(_ review: RemovalReview, at now: Date = Date()) throws -> URLRequest {
        guard authorizesDispatch(at: now), review.pairingDigest == pairing?.digest else {
            throw Failure.pairingUnavailable
        }
        let body = try JSONEncoder().encode([
            "review_id": review.reviewID.uuidString.lowercased(),
            "generation": review.generation.uuidString.lowercased(),
        ])
        return request("remove", type: "application/json", body: body)
    }

    func activationReviewRequest(_ pin: Pin, action: Capability, catalog: Catalog) throws -> URLRequest {
        guard catalog.pairingDigest == pairing?.digest else { throw Failure.pairingUnavailable }
        guard catalog.packages.contains(where: { $0.pin == pin && $0.capabilities.contains(action) })
        else { throw Failure.invalidResponse }
        let body = try JSONEncoder().encode(ActivationReviewRequest(
            generation: catalog.generation.uuidString.lowercased(), pin: pin, action: action
        ))
        return request("activation-review", type: "application/json", body: body)
    }

    func activationRequest(_ review: ActivationReview) throws -> URLRequest {
        guard review.pairingDigest == pairing?.digest else { throw Failure.pairingUnavailable }
        let body = try JSONEncoder().encode([
            "review_id": review.reviewID.uuidString.lowercased(),
            "generation": review.generation.uuidString.lowercased(),
        ])
        return request("activate", type: "application/json", body: body)
    }

    func activationStatusRequest(_ skill: ActivatedSkill, at now: Date = Date()) throws -> URLRequest {
        guard skill.isCurrent(at: now) else { throw Failure.invalidResponse }
        return try leaseRequest("activation-status", skill: skill)
    }

    func deactivationRequest(_ skill: ActivatedSkill) throws -> URLRequest {
        try leaseRequest("deactivate", skill: skill)
    }

    private func leaseRequest(_ path: String, skill: ActivatedSkill) throws -> URLRequest {
        guard skill.pairingDigest == pairing?.digest else { throw Failure.pairingUnavailable }
        let body = try JSONEncoder().encode([
            "activation_id": skill.activationID.uuidString.lowercased(),
            "generation": skill.generation.uuidString.lowercased(),
        ])
        return request(path, type: "application/json", body: body)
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
        let archiveDigest = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        return try decodeReview(data, expectedArchiveDigest: archiveDigest)
    }

    private static func decodeReview(_ data: Data, expectedArchiveDigest: String) throws -> Review {
        guard data.count <= responseLimit else { throw Failure.invalidResponse }
        let review = try JSONDecoder().decode(Review.self, from: data)
        guard review.archiveDigest == expectedArchiveDigest, review.package.isValid,
              review.guidance.utf8.count <= 16_384, review.guidance.hasVisibleText,
              review.isValidInstalledBaseline else { throw Failure.invalidResponse }
        return review
    }

    func decodeMarketplace(_ data: Data) throws -> [MarketplaceEntry] {
        guard data.count <= Self.catalogResponseLimit,
              let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              Set(fields.keys) == ["entries"], let rawEntries = fields["entries"] as? [[String: Any]],
              rawEntries.count <= 32, rawEntries.allSatisfy({ entry in
                  Set(entry.keys) == ["package", "archive_digest"] && Self.hasPackageShape(entry["package"])
              }) else { throw Failure.invalidResponse }
        let decoded = try JSONDecoder().decode(MarketplaceResponse.self, from: data)
        guard decoded.entries.allSatisfy({ $0.package.isValid && $0.archiveDigest.matchesEntire("[a-f0-9]{64}") }),
              Set(decoded.entries.map { "\($0.package.pin.name)@\($0.package.pin.version)" }).count == decoded.entries.count
        else { throw Failure.invalidResponse }
        let authorization = marketplaceAuthorization
        return decoded.entries.map { entry in
            var entry = entry
            entry.authorization = authorization
            return entry
        }
    }

    func decodeMarketplaceReview(_ data: Data, entry: MarketplaceEntry) throws -> Review {
        guard entry.authorization == marketplaceAuthorization else { throw Failure.pairingUnavailable }
        guard data.count <= Self.responseLimit,
              let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              Set(fields.keys) == ["review_id", "archive_digest", "package", "guidance", "previous_version", "previous_package"],
              let reviewID = fields["review_id"] as? String, Self.canonicalUUID(reviewID) != nil,
              Self.hasPackageShape(fields["package"]),
              Self.hasMarketplaceBaselineShape(fields["previous_package"]) else { throw Failure.invalidResponse }
        var review = try Self.decodeReview(data, expectedArchiveDigest: entry.archiveDigest)
        guard review.package == entry.package else { throw Failure.invalidResponse }
        review.pairingDigest = pairing?.digest
        return review
    }

    static func decodeMarketplaceReportReceipt(_ data: Data) throws -> UUID {
        guard data.count <= reportResponseLimit,
              let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: String],
              let reportID = fields["report_id"], let identifier = canonicalUUIDv4(reportID),
              data == Data(#"{"report_id":"\#(reportID)","status":"received"}"#.utf8)
        else { throw Failure.invalidResponse }
        return identifier
    }

    private static func hasPackageShape(_ value: Any?) -> Bool {
        guard let package = value as? [String: Any],
              Set(package.keys) == ["pin", "source", "source_revision", "license", "permissions",
                                    "capabilities", "context_requirements", "dependencies"],
              let dependencies = package["dependencies"] as? [[String: Any]], dependencies.count <= 16
        else { return false }
        return hasPinShape(package["pin"]) && dependencies.allSatisfy { hasPinShape($0) }
    }

    private static func hasMarketplaceBaselineShape(_ value: Any?) -> Bool {
        if value is NSNull { return true }
        guard let package = value as? [String: Any], Set(package.keys) == ["pin", "permissions", "capabilities"] else {
            return false
        }
        return hasPinShape(package["pin"])
    }

    private static func hasPinShape(_ value: Any?) -> Bool {
        guard let pin = value as? [String: Any] else { return false }
        return Set(pin.keys) == ["name", "version", "digest"]
    }

    static func decodeInstallation(_ data: Data, review: Review) throws -> Installation {
        guard data.count <= responseLimit else { throw Failure.invalidResponse }
        let installation = try JSONDecoder().decode(Installation.self, from: data)
        guard installation.pins.allSatisfy(\.isValid),
              Set(installation.pins.map(\.name)).count == installation.pins.count,
              installation.pins.contains(review.package.pin) else { throw Failure.invalidResponse }
        return installation
    }

    static func decodeCatalog(_ data: Data) throws -> Catalog {
        let response = try decode(CatalogResponse.self, data: data, keys: ["generation", "packages", "rollback"],
                                  limit: catalogResponseLimit)
        guard let generation = canonicalUUID(response.generation),
              validInstalledGraph(response.packages) else { throw Failure.invalidResponse }
        if let pin = response.rollback {
            guard pin.isValid, let active = response.packages.first(where: { $0.pin.name == pin.name }),
                  earlier(pin.version, than: active.pin.version) else { throw Failure.invalidResponse }
        }
        return Catalog(generation: generation, packages: response.packages, rollback: response.rollback)
    }

    static func decodeRollbackReview(_ data: Data, catalog: Catalog) throws -> RollbackReview {
        let response = try decode(RollbackReviewResponse.self, data: data,
                                  keys: ["review_id", "generation", "current", "previous"])
        guard let reviewID = canonicalUUID(response.review_id),
              canonicalUUID(response.generation) == catalog.generation,
              let current = catalog.packages.first(where: { $0.pin.name == response.current.pin.name }),
              response.current == current, response.previous.pin.name == current.pin.name,
              response.previous.pin == catalog.rollback,
              Set(response.previous.permissions).isSubset(of: current.permissions) else { throw Failure.invalidResponse }
        let restored = catalog.packages.map { $0.pin == current.pin ? response.previous : $0 }
        guard validInstalledGraph(restored) else { throw Failure.invalidResponse }
        return RollbackReview(reviewID: reviewID, generation: catalog.generation, current: current,
                              previous: response.previous, restoredPins: Set(restored.map(\.pin)),
                              pairingDigest: catalog.pairingDigest)
    }

    static func decodeRollback(_ data: Data, review: RollbackReview) throws -> Installation {
        let response = try decode(InstallationChangeResponse.self, data: data, keys: ["generation", "pins"])
        guard let generation = canonicalUUID(response.generation), generation != review.generation,
              response.pins.count == review.restoredPins.count, Set(response.pins) == review.restoredPins
        else { throw Failure.invalidResponse }
        return Installation(generation: generation, pins: response.pins)
    }

    static func decodeRemovalReview(_ data: Data, catalog: Catalog, pin: Pin) throws -> RemovalReview {
        let response = try decode(RemovalReviewResponse.self, data: data, keys: ["review_id", "generation", "current"]) {
            hasPackageShape($0["current"])
        }
        guard let reviewID = canonicalUUIDv4(response.review_id),
              canonicalUUIDv4(response.generation) == catalog.generation,
              let current = catalog.packages.first(where: { $0.pin == pin }), response.current == current
        else { throw Failure.invalidResponse }
        let remaining = catalog.packages.filter { $0.pin != pin }
        guard validInstalledGraph(remaining) else { throw Failure.invalidResponse }
        return RemovalReview(reviewID: reviewID, generation: catalog.generation, current: current,
                             remainingPackages: remaining, pairingDigest: catalog.pairingDigest)
    }

    static func decodeRemoval(_ data: Data, review: RemovalReview) throws -> Catalog {
        let response = try decode(InstallationChangeResponse.self, data: data, keys: ["generation", "pins"]) { fields in
            guard let pins = fields["pins"] as? [[String: Any]], pins.count <= 64 else { return false }
            return pins.allSatisfy { hasPinShape($0) }
        }
        let remaining = review.remainingPackages.map(\.pin)
        guard let generation = canonicalUUIDv4(response.generation), generation != review.generation,
              response.pins.count == remaining.count, Set(response.pins) == Set(remaining)
        else { throw Failure.invalidResponse }
        return Catalog(generation: generation, packages: review.remainingPackages, rollback: nil,
                       pairingDigest: review.pairingDigest)
    }

    static func decodeActivationReview(_ data: Data, catalog: Catalog, pin: Pin,
                                       action: Capability) throws -> ActivationReview {
        let response = try decode(ActivationReviewResponse.self, data: data,
                                  keys: ["review_id", "generation", "package", "action", "guidance"])
        guard let reviewID = canonicalUUID(response.review_id),
              canonicalUUID(response.generation) == catalog.generation, response.action == action,
              let installed = catalog.packages.first(where: { $0.pin == pin && $0.capabilities.contains(action) }),
              response.package == installed, response.guidance.utf8.count <= 16_384, response.guidance.hasVisibleText
        else { throw Failure.invalidResponse }
        return ActivationReview(reviewID: reviewID, generation: catalog.generation, package: installed,
                                action: action, guidance: response.guidance, pairingDigest: catalog.pairingDigest)
    }

    static func decodeActivation(_ data: Data, review: ActivationReview, at now: Date,
                                 notAfter deadline: Date? = nil) throws -> ActivatedSkill {
        let (lease, id, generation) = try decodeLease(data)
        guard generation == review.generation, lease.pin == review.package.pin, lease.action == review.action
        else { throw Failure.invalidResponse }
        let durationEnd = now.addingTimeInterval(Double(lease.expires_in))
        let expiresAt = min(durationEnd, deadline ?? durationEnd)
        guard now < expiresAt else { throw Failure.invalidResponse }
        return ActivatedSkill(pin: review.package.pin, action: review.action, guidance: review.guidance,
                              expiresAt: expiresAt, activationID: id, generation: generation,
                              requestedAt: now, pairingDigest: review.pairingDigest)
    }

    static func validateActivationResponse(_ data: Data, matches skill: ActivatedSkill, at now: Date) throws {
        let (lease, id, generation) = try decodeLease(data)
        guard skill.isCurrent(at: now), id == skill.activationID, generation == skill.generation,
              lease.pin == skill.pin, lease.action == skill.action else { throw Failure.invalidResponse }
    }

    static func decodeDeactivation(_ data: Data) throws {
        let response = try decode(DeactivationResponse.self, data: data, keys: ["revoked"])
        guard response.revoked else { throw Failure.invalidResponse }
    }

    private static func decodeLease(_ data: Data) throws -> (ActivationLeaseResponse, UUID, UUID) {
        let lease = try decode(ActivationLeaseResponse.self, data: data,
                               keys: ["activation_id", "generation", "pin", "action", "expires_in"])
        guard let id = canonicalUUID(lease.activation_id), let generation = canonicalUUID(lease.generation),
              (1...120).contains(lease.expires_in) else { throw Failure.invalidResponse }
        return (lease, id, generation)
    }

    private static func decode<T: Decodable>(
        _ type: T.Type, data: Data, keys: Set<String>, limit: Int = SkillOperatorClient.responseLimit,
        validate: ([String: Any]) -> Bool = { _ in true }
    ) throws -> T {
        guard data.count <= limit, let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              Set(fields.keys) == keys, validate(fields) else { throw Failure.invalidResponse }
        return try JSONDecoder().decode(type, from: data)
    }

    private static func canonicalUUID(_ text: String) -> UUID? {
        guard let value = UUID(uuidString: text), value.uuidString.lowercased() == text else { return nil }
        return value
    }

    private static func canonicalUUIDv4(_ text: String) -> UUID? {
        guard let identifier = canonicalUUID(text), identifier.uuid.6 >> 4 == 4,
              identifier.uuid.8 & 0xc0 == 0x80 else { return nil }
        return identifier
    }

    private static func validInstalledGraph(_ packages: [Package]) -> Bool {
        guard packages.count <= 64, packages.allSatisfy(\.isValid),
              Set(packages.map(\.pin.name)).count == packages.count else { return false }
        var remaining = packages
        var resolved: Set<Pin> = []
        while let index = remaining.firstIndex(where: { $0.dependencies.allSatisfy(resolved.contains) }) {
            resolved.insert(remaining.remove(at: index).pin)
        }
        return remaining.isEmpty
    }

    private static func earlier(_ previous: String, than current: String) -> Bool {
        for (older, newer) in zip(previous.split(separator: "."), current.split(separator: ".")) where older != newer {
            return older.count == newer.count ? older < newer : older.count < newer.count
        }
        return false
    }

    private static func validTraits(_ permissions: [Permission], _ capabilities: [Capability]) -> Bool {
        Set(permissions).count == permissions.count
            && !capabilities.isEmpty && Set(capabilities).count == capabilities.count
    }

    private static func isVersion(_ version: String) -> Bool {
        version.utf8.count <= 32 && version.matchesEntire("(0|[1-9][0-9]*)(\\.(0|[1-9][0-9]*)){2}")
    }

    private func request(_ path: String, type: String? = nil, body: Data? = nil) -> URLRequest {
        var request = URLRequest(
            url: endpoint.appending(path: path), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.timeout
        )
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    private func send(
        _ request: URLRequest, limit: Int = SkillOperatorClient.responseLimit, context: ResponseContext = .standard
    ) async throws -> Data {
        if let pairing {
            try Task.checkCancellation()
            guard authorizesDispatch(at: Date()) else { throw Failure.pairingUnavailable }
            let response = try await withThrowingTaskGroup(of: PinnedLocalHTTP.Response.self) { group in
                group.addTask {
                    try await PinnedLocalHTTP.exchange(
                        to: request, leaf: pairing.certificate, authority: pairing.authority,
                        limit: limit, allowDispatch: { authorizesDispatch(at: Date()) }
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
            let bodyLimit = response.status == 200 ? limit : Self.errorResponseLimit
            return try Self.responseBody(
                status: response.status, jsonBody: response.jsonBody(upTo: bodyLimit), context: context
            )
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
              http.url == request.url, http.mimeType == "application/json", context.accepts(http.statusCode)
        else { throw Failure.invalidResponse }
        let bodyLimit = http.statusCode == 200 ? limit : Self.errorResponseLimit
        guard http.expectedContentLength <= bodyLimit else { throw Failure.invalidResponse }
        var data = Data()
        for try await byte in bytes {
            guard data.count < bodyLimit else { throw Failure.invalidResponse }
            data.append(byte)
        }
        try Task.checkCancellation()
        return try Self.responseBody(status: http.statusCode, jsonBody: data, context: context)
    }

    static func responseBody(status: Int, jsonBody: Data?, context: ResponseContext = .standard) throws -> Data {
        guard let jsonBody, context.accepts(status) else { throw Failure.invalidResponse }
        if status == 200 { return jsonBody }
        if status == 410, jsonBody == Data(#"{"error":"skill_withdrawn"}"#.utf8) {
            throw Failure.skillWithdrawn
        }
        if (status == 401 && jsonBody == Data(#"{"error":"unauthorized"}"#.utf8))
            || (status == 403 && jsonBody == Data(#"{"error":"policy_blocked"}"#.utf8)) {
            throw Failure.pairingUnavailable
        }
        if context == .marketplaceReport, status == 409, jsonBody == Data(#"{"error":"marketplace_entry_unavailable"}"#.utf8) {
            throw Failure.marketplaceEntryUnavailable
        }
        if context == .marketplaceReport, status == 503, jsonBody == Data(#"{"error":"marketplace_reporting_unavailable"}"#.utf8) {
            throw Failure.marketplaceReportingUnavailable
        }
        if context == .removal, status == 409 {
            if jsonBody == Data(#"{"error":"review_stale"}"#.utf8) { throw Failure.removalReviewStale }
            if jsonBody == Data(#"{"error":"removal_unavailable"}"#.utf8) { throw Failure.removalUnavailable }
        }
        throw Failure.invalidResponse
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
