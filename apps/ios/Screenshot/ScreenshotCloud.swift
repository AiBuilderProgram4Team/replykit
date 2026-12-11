#if DEBUG
import Foundation
import Security

struct ScreenshotCloudApproval: Identifiable, Sendable {
    enum Operation: Sendable {
        case reply(String)
        case managedWorkspace(String, ManagedScreenshotSession.Mode, ManagedScreenshotSession.ReplyLanguage)
        case managedFollowUp(UUID, String, String, ManagedScreenshotSession.Turn?)
        case discussion(ScreenshotDiscussion.Question, String, ScreenshotOnDeviceModel.Prompt)
    }

    let id = UUID()
    let excerptRevision: UUID
    let credentialRevision: UUID
    let operation: Operation

    var managedMode: ManagedScreenshotSession.Mode? {
        switch operation {
        case let .managedWorkspace(_, mode, _): mode
        case .managedFollowUp: .live
        default: nil
        }
    }

    var excerpt: String {
        switch operation {
        case let .reply(excerpt), let .managedWorkspace(excerpt, _, _), let .managedFollowUp(_, excerpt, _, _): excerpt
        case let .discussion(_, _, prompt): prompt.approvedExcerpt
        }
    }
    var question: String? {
        guard case let .discussion(_, _, prompt) = operation else { return nil }
        return prompt.latestQuestion
    }
    var history: [ScreenshotOnDeviceModel.Prompt.Turn] {
        guard case let .discussion(_, _, prompt) = operation else { return [] }
        return prompt.recentTurns
    }
    var includeDraft: Bool {
        guard case let .discussion(_, _, prompt) = operation else { return false }
        return prompt.includeReplyDraft
    }
}

struct ScreenshotCloudReply: Identifiable {
    let id = UUID()
    let reply: OfflineReply
    let excerptRevision: UUID
    let credentialRevision: UUID
    let managedMode: ManagedScreenshotSession.Mode?
    let possibleReaction: String?
    var text: String { reply.text }
    var strategy: String { reply.strategy }
    var tradeoff: String { reply.tradeoff }
}

struct ManagedScreenshotConversation {
    let id: UUID
    let excerpt: String
    let workspace: ManagedScreenshotSession.Workspace
    let supportsFollowUp: Bool
    var turns: [ManagedScreenshotSession.Turn] = []
}

struct ScreenshotCloudCredentialStore {
    struct Credential: Codable {
        let key: String
        let revision: UUID
    }

    enum Failure: Error {
        case invalidConfiguration
        case unavailable
    }

    private var scope: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.communication.spike.screenshot.openrouter",
            kSecAttrAccount as String: "v1",
            kSecAttrSynchronizable as String: false,
        ]
    }

    func read() throws -> Credential? {
        var query = scope
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnAttributes as String] = true
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecItemNotFound:
            return nil
        case errSecSuccess:
            guard let item = result as? [String: Any],
                  item[kSecAttrAccessible as String] as? String == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String,
                  let data = item[kSecValueData as String] as? Data, data.count <= 1_024,
                  let credential = try? JSONDecoder().decode(Credential.self, from: data),
                  OpenRouterReplyClient.validateKey(credential.key) else { throw Failure.unavailable }
            return credential
        default:
            throw Failure.unavailable
        }
    }

    func save(_ key: String, workspaceConfirmed: Bool, dedicatedKeyConfirmed: Bool) throws {
        guard workspaceConfirmed, dedicatedKeyConfirmed, OpenRouterReplyClient.validateKey(key) else {
            throw Failure.invalidConfiguration
        }
        let credential = Credential(key: key, revision: UUID())
        let attributes: [String: Any] = [
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: try JSONEncoder().encode(credential),
        ]
        switch SecItemUpdate(scope as CFDictionary, attributes as CFDictionary) {
        case errSecSuccess: return
        case errSecItemNotFound:
            let item = scope.merging(attributes) { _, newValue in newValue }
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw Failure.unavailable }
        default: throw Failure.unavailable
        }
    }

    func remove() throws {
        let result = SecItemDelete(scope as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw Failure.unavailable }
    }
}
#endif
