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
    let id: UUID
    let personID: UUID
    let revision: UUID
    let recordedAt: Date
    let observations: [MemoryObservation]

    func matches(_ grant: ScreenshotPersonGrant, at now: Date) -> Bool {
        personID == grant.id && revision == grant.revision && recordedAt <= now && now < grant.expiresAt
    }
}

struct ScreenshotPeopleEnvelope: Codable, Sendable {
    let senderKey: Data
    let expiresAt: Date
    let sealed: Data

    enum Failure: Error {
        case unavailable, invalid, full
    }

    static func seal(
        _ entry: ScreenshotPersonUpdate, grant: ScreenshotPersonGrant, to receiver: Curve25519.KeyAgreement.PublicKey
    ) throws -> Self {
        guard entry.matches(grant, at: entry.recordedAt), (1...4).contains(entry.observations.count) else {
            throw Failure.invalid
        }
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let senderKey = ephemeral.publicKey.rawRepresentation
        let expiry = min(grant.expiresAt, entry.recordedAt.addingTimeInterval(86_400))
        let secret = key(try ephemeral.sharedSecretFromKeyAgreement(with: receiver))
        let payload = try JSONEncoder().encode(entry)
        guard payload.count <= 5_000,
              let sealed = try AES.GCM.seal(payload, using: secret, authenticating: binding(senderKey, expiry)).combined
        else { throw Failure.invalid }
        return Self(senderKey: senderKey, expiresAt: expiry, sealed: sealed)
    }

    func open(with receiver: Curve25519.KeyAgreement.PrivateKey, at now: Date) throws -> ScreenshotPersonUpdate {
        guard expiresAt.timeIntervalSinceReferenceDate.isFinite, now < expiresAt,
              (1...5_032).contains(sealed.count) else { throw Failure.invalid }
        let sender = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: senderKey)
        let secret = Self.key(try receiver.sharedSecretFromKeyAgreement(with: sender))
        let data = try AES.GCM.open(.init(combined: sealed), using: secret,
                                    authenticating: Self.binding(senderKey, expiresAt))
        let entry = try JSONDecoder().decode(ScreenshotPersonUpdate.self, from: data)
        guard entry.recordedAt <= now, expiresAt <= entry.recordedAt.addingTimeInterval(86_400),
              (1...4).contains(entry.observations.count)
        else { throw Failure.invalid }
        return entry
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
        if directory.people.isEmpty {
            try clearDirectory()
            return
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

    func enqueue(_ entry: ScreenshotPersonUpdate, for grant: ScreenshotPersonGrant, at now: Date) throws {
        guard now.timeIntervalSince(entry.recordedAt) >= 0, now.timeIntervalSince(entry.recordedAt) <= 300,
              entry.matches(grant, at: now) else { throw ScreenshotPeopleEnvelope.Failure.invalid }
        try createFolder(pending)
        try coordinate {
            let directory = try readDirectory(at: Date())
            guard directory.people.contains(grant) else { throw ScreenshotPeopleEnvelope.Failure.invalid }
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
                    entry = try Self.read(ScreenshotPeopleEnvelope.self, file, limit: 8_192).open(with: key, at: now)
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
            let expiry = try? Self.read(ScreenshotPeopleEnvelope.self, file, limit: 8_192).expiresAt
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
