import CryptoKit
import Foundation

struct ScreenshotPersonGrant: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let revision: UUID
    let label: String
    let expiresAt: Date
}

struct ScreenshotPeopleDirectory: Codable, Sendable {
    let receiverKey: Data
    let people: [ScreenshotPersonGrant]
}

struct ScreenshotPersonUpdate: Codable, Equatable, Sendable {
    static let lifetime: TimeInterval = 86_400
    static let maxExcerptBytes = 2_800

    let id: UUID
    let personID: UUID
    let revision: UUID
    let recordedAt: Date
    let observations: [MemoryObservation]
    let confirmedExcerpt: String?
    let newPersonName: String?

    init(id: UUID, personID: UUID, revision: UUID, recordedAt: Date, observations: [MemoryObservation],
         confirmedExcerpt: String? = nil, newPersonName: String? = nil) {
        self.id = id
        self.personID = personID
        self.revision = revision
        self.recordedAt = recordedAt
        self.observations = observations
        self.confirmedExcerpt = confirmedExcerpt
        self.newPersonName = newPersonName
    }

    var expiresAt: Date { recordedAt.addingTimeInterval(Self.lifetime) }

    func isCurrent(at now: Date) -> Bool { recordedAt <= now && now < expiresAt }

    func matches(_ grant: ScreenshotPersonGrant, at now: Date) -> Bool {
        newPersonName == nil && personID == grant.id && revision == grant.revision && isCurrent(at: now) && now < grant.expiresAt
    }

    var hasValidContent: Bool {
        guard let confirmedExcerpt else { return newPersonName == nil && (1...4).contains(observations.count) }
        guard observations.isEmpty, confirmedExcerpt.utf8.count <= Self.maxExcerptBytes,
              !confirmedExcerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              confirmedExcerpt.unicodeScalars.allSatisfy({
                  $0.properties.generalCategory != .control || [9, 10, 13].contains($0.value)
              }) else { return false }
        guard let newPersonName else { return true }
        return Self.normalizedPersonName(newPersonName) != nil && personID != id && personID != revision && revision != id
    }

    static func normalizedPersonName(_ name: String) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 240,
              !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return nil }
        return name
    }
}

struct ScreenshotPeopleEnvelope: Codable, Sendable {
    static let wireLimit = 9_000
    private static let payloadLimit = 6_500
    private static let observationPayloadLimit = 5_000

    let senderKey: Data
    let expiresAt: Date
    let sealed: Data

    enum Failure: Error {
        case unavailable, invalid, full
    }

    static func seal(
        _ entry: ScreenshotPersonUpdate, grant: ScreenshotPersonGrant?, to receiver: Curve25519.KeyAgreement.PublicKey
    ) throws -> Self {
        guard entry.hasValidContent, entry.isCurrent(at: entry.recordedAt),
              grant.map({ entry.matches($0, at: entry.recordedAt) }) ?? (entry.newPersonName != nil) else {
            throw Failure.invalid
        }
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let senderKey = ephemeral.publicKey.rawRepresentation
        let expiry = min(grant?.expiresAt ?? entry.expiresAt, entry.expiresAt)
        let secret = key(try ephemeral.sharedSecretFromKeyAgreement(with: receiver))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let payload = try encoder.encode(entry)
        guard payload.count <= payloadLimit(for: entry),
              let sealed = try AES.GCM.seal(payload, using: secret, authenticating: binding(senderKey, expiry)).combined
        else { throw Failure.invalid }
        return Self(senderKey: senderKey, expiresAt: expiry, sealed: sealed)
    }

    func open(with receiver: Curve25519.KeyAgreement.PrivateKey, at now: Date) throws -> ScreenshotPersonUpdate {
        guard expiresAt.timeIntervalSinceReferenceDate.isFinite, now < expiresAt,
              (1...(Self.payloadLimit + 32)).contains(sealed.count) else { throw Failure.invalid }
        let sender = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: senderKey)
        let secret = Self.key(try receiver.sharedSecretFromKeyAgreement(with: sender))
        let data = try AES.GCM.open(.init(combined: sealed), using: secret,
                                    authenticating: Self.binding(senderKey, expiresAt))
        let entry = try JSONDecoder().decode(ScreenshotPersonUpdate.self, from: data)
        guard entry.isCurrent(at: now), entry.recordedAt < expiresAt, expiresAt <= entry.expiresAt,
              entry.hasValidContent, data.count <= Self.payloadLimit(for: entry)
        else { throw Failure.invalid }
        return entry
    }

    private static func payloadLimit(for entry: ScreenshotPersonUpdate) -> Int {
        entry.confirmedExcerpt == nil ? observationPayloadLimit : payloadLimit
    }

    private static func key(_ shared: SharedSecret) -> SymmetricKey {
        shared.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: Data(), sharedInfo: Data("replykit-screenshot-people-v1".utf8), outputByteCount: 32
        )
    }

    private static func binding(_ sender: Data, _ expiry: Date) -> Data {
        sender + Data(String(expiry.timeIntervalSinceReferenceDate.bitPattern).utf8)
    }
}

#if os(iOS)
struct ScreenshotPeopleInbox {
    private let folder: URL
    private var directoryFile: URL { folder.appending(path: "people.json", directoryHint: .notDirectory) }
    private var pending: URL { folder.appending(path: "pending", directoryHint: .isDirectory) }

    init?() {
        guard let group = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.local.communication.spike.people"
        ) else { return nil }
        folder = group.appending(path: "ScreenshotPeople", directoryHint: .isDirectory)
    }

    func readDirectory(at now: Date) throws -> ScreenshotPeopleDirectory {
        let directory = try Self.read(ScreenshotPeopleDirectory.self, directoryFile, limit: 18_000)
        guard directory.people.count <= 20, directory.receiverKey.count == 32 else {
            throw ScreenshotPeopleEnvelope.Failure.invalid
        }
        return .init(receiverKey: directory.receiverKey, people: directory.people.filter { now < $0.expiresAt })
    }

    func publish(_ directory: ScreenshotPeopleDirectory) throws {
        guard directory.people.count <= 20, directory.receiverKey.count == 32 else {
            throw ScreenshotPeopleEnvelope.Failure.invalid
        }
        try createFolder(folder)
        try JSONEncoder().encode(directory).write(to: directoryFile, options: [.atomic, .completeFileProtection])
    }

    func clearDirectory() throws {
        do {
            try FileManager.default.removeItem(at: directoryFile)
        } catch CocoaError.fileNoSuchFile {}
    }

    func clear() throws {
        try clearDirectory()
        if FileManager.default.fileExists(atPath: pending.path) {
            try coordinate { for file in try pendingFiles() { try remove(file) } }
        }
    }

    func enqueue(_ entry: ScreenshotPersonUpdate, for grant: ScreenshotPersonGrant?, at now: Date,
                 expectedReceiverKey: Data? = nil) throws {
        guard now.timeIntervalSince(entry.recordedAt) >= 0, now.timeIntervalSince(entry.recordedAt) <= 300,
              entry.hasValidContent else { throw ScreenshotPeopleEnvelope.Failure.invalid }
        try createFolder(pending)
        try coordinate {
            let current = Date()
            let directory = try readDirectory(at: current)
            if let grant {
                guard entry.matches(grant, at: current), directory.people.contains(grant),
                      expectedReceiverKey.map({ $0 == directory.receiverKey }) ?? true else {
                    throw ScreenshotPeopleEnvelope.Failure.invalid
                }
            } else {
                guard entry.newPersonName != nil, expectedReceiverKey == directory.receiverKey,
                      !directory.people.contains(where: { $0.id == entry.personID }) else {
                    throw ScreenshotPeopleEnvelope.Failure.invalid
                }
            }
            try prune(at: now)
            let file = pending.appending(path: "\(entry.id.uuidString).json", directoryHint: .notDirectory)
            guard !FileManager.default.fileExists(atPath: file.path) else { return }
            let files = try pendingFiles()
            guard files.count < 32 else { throw ScreenshotPeopleEnvelope.Failure.full }
            let receiver = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: directory.receiverKey)
            let envelope = try ScreenshotPeopleEnvelope.seal(entry, grant: grant, to: receiver)
            try JSONEncoder().encode(envelope).write(to: file, options: [.atomic, .completeFileProtection])
        }
    }

    func consume(
        with key: Curve25519.KeyAgreement.PrivateKey, at now: Date, store: (ScreenshotPersonUpdate) throws -> Void
    ) throws {
        guard FileManager.default.fileExists(atPath: pending.path) else { return }
        try coordinate {
            for file in try pendingFiles() {
                let entry: ScreenshotPersonUpdate
                do {
                    entry = try Self.read(ScreenshotPeopleEnvelope.self, file, limit: ScreenshotPeopleEnvelope.wireLimit).open(with: key, at: now)
                } catch let failure as CocoaError where failure.code == .fileReadNoPermission {
                    throw failure
                } catch {
                    try remove(file)
                    continue
                }
                try store(entry)
                try remove(file)
            }
        }
    }

    private func coordinate(_ operation: () throws -> Void) throws {
        var coordinationError: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator().coordinate(writingItemAt: pending, options: [], error: &coordinationError) { _ in
            result = Result(catching: operation)
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw ScreenshotPeopleEnvelope.Failure.unavailable }
        try result.get()
    }

    private func prune(at now: Date) throws {
        for file in try pendingFiles() {
            let expiry = try? Self.read(ScreenshotPeopleEnvelope.self, file, limit: ScreenshotPeopleEnvelope.wireLimit).expiresAt
            if expiry.map({ now >= $0 }) ?? true { try remove(file) }
        }
    }

    private func pendingFiles() throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(at: pending, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil }
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    private func createFolder(_ folder: URL) throws {
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete]
        )
        var destination = folder
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try destination.setResourceValues(attributes)
    }

    private func remove(_ file: URL) throws {
        do {
            try FileManager.default.removeItem(at: file)
        } catch CocoaError.fileNoSuchFile {}
    }

    private static func read<Value: Decodable>(_ type: Value.Type, _ file: URL, limit: Int) throws -> Value {
        let properties = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink == false else {
            throw ScreenshotPeopleEnvelope.Failure.invalid
        }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        guard let bytes = try input.read(upToCount: limit + 1), (1...limit).contains(bytes.count) else {
            throw ScreenshotPeopleEnvelope.Failure.invalid
        }
        return try JSONDecoder().decode(type, from: bytes)
    }
}
#endif
