import CryptoKit
import Foundation
import Security

enum LocalMemoryPersistence {
    enum Failure: Error {
        case keyUnavailable
    }

    private static var directory: URL {
        URL.applicationSupportDirectory.appending(path: "PrivateMemory", directoryHint: .isDirectory)
    }

    private static var keyQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.communication.spike.memory",
            kSecAttrAccount as String: "v1",
            kSecAttrSynchronizable as String: false
        ]
    }

    static func open(creating: Bool = false) throws -> LocalPreferenceStore? {
        var directory = Self.directory
        let database = directory.appending(path: "preferences.sqlite", directoryHint: .notDirectory)
        let existingDatabase = FileManager.default.fileExists(atPath: database.path)
        guard creating || existingDatabase else { return nil }
        let key = try key(creating: creating && !existingDatabase)

        if !existingDatabase {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete]
            )
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: directory.path)
            var resources = URLResourceValues()
            resources.isExcludedFromBackup = true
            try directory.setResourceValues(resources)
            try Data().write(to: database, options: [.withoutOverwriting, .completeFileProtection])
        }
        return try LocalPreferenceStore(url: database, key: key)
    }

    static func reset() throws {
        try ScreenshotPeopleInbox()?.clear()
        do {
            try FileManager.default.removeItem(at: directory)
        } catch CocoaError.fileNoSuchFile {}

        switch SecItemDelete(keyQuery as CFDictionary) {
        case errSecSuccess, errSecItemNotFound: break
        default: throw Failure.keyUnavailable
        }
    }

    static func refreshScreenshotPeople() {
        guard let inbox = ScreenshotPeopleInbox() else { return }
        do {
            var store = try open()
            let material = HKDF<SHA256>.deriveKey(
                inputKeyMaterial: try key(creating: store == nil),
                info: Data("replykit-screenshot-people-key-v1".utf8), outputByteCount: 32
            )
            let receiver = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: material.withUnsafeBytes { Data($0) })
            let defaults = UserDefaults.standard
            let owner: UUID
            if let existing = defaults.string(forKey: "localMemoryOwner").flatMap(UUID.init(uuidString:)) {
                owner = existing
            } else {
                owner = UUID()
                defaults.set(owner.uuidString, forKey: "localMemoryOwner")
            }
            let now = Date()
            try inbox.consume(with: receiver, at: now) { update in
                do {
                    if update.newPersonName != nil {
                        if store == nil { store = try open(creating: true) }
                        guard let store else { throw Failure.keyUnavailable }
                        try store.importScreenshotPerson(update, ownerID: owner, at: Date())
                    } else if let store, let person = try store.people(ownerID: owner).first(where: { $0.id == update.personID }) {
                        try store.importScreenshotMemory(update, for: person, at: Date())
                    }
                } catch LocalPreferenceStore.StoreError.inactiveConsent {
                } catch LocalPreferenceStore.StoreError.invalidInput {
                }
            }
            guard let store else {
                try inbox.publish(.init(receiverKey: receiver.publicKey.rawRepresentation, people: []))
                return
            }
            let people = try store.people(ownerID: owner)
            let grants = try people.compactMap { person in
                try store.screenshotMemoryGrant(for: person, label: person.label(in: people), at: now)
            }
            let recent = try grants.map { grant in
                guard let person = people.first(where: { $0.id == grant.id }) else {
                    throw LocalPreferenceStore.StoreError.inactiveConsent
                }
                return (grant, try store.personMemory(for: person, at: now, limit: 1).first?.recordedAt ?? .distantPast)
            }.sorted {
                if $0.1 == $1.1 { return $0.0.label.localizedStandardCompare($1.0.label) == .orderedAscending }
                return $0.1 > $1.1
            }
            try inbox.publish(.init(receiverKey: receiver.publicKey.rawRepresentation, people: recent.prefix(20).map(\.0)))
        } catch {
            try? inbox.clearDirectory()
        }
    }

    private static func key(creating: Bool) throws -> SymmetricKey {
        var query = keyQuery
        query[kSecReturnAttributes as String] = true
        query[kSecReturnData as String] = true
        var matching: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &matching)
        if status == errSecSuccess {
            guard let item = matching as? [String: Any],
                  item[kSecAttrAccessible as String] as? String == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String,
                  let data = item[kSecValueData as String] as? Data, data.count == 32
            else { throw Failure.keyUnavailable }
            return SymmetricKey(data: data)
        }
        guard status == errSecItemNotFound, creating else { throw Failure.keyUnavailable }

        let key = SymmetricKey(size: .bits256)
        var attributes = keyQuery
        attributes[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        switch SecItemAdd(attributes as CFDictionary, nil) {
        case errSecSuccess: return key
        case errSecDuplicateItem: return try self.key(creating: false)
        default: throw Failure.keyUnavailable
        }
    }
}
