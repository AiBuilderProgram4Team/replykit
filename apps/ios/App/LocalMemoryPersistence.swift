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
        do {
            try FileManager.default.removeItem(at: directory)
        } catch CocoaError.fileNoSuchFile {}

        switch SecItemDelete(keyQuery as CFDictionary) {
        case errSecSuccess, errSecItemNotFound: break
        default: throw Failure.keyUnavailable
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
