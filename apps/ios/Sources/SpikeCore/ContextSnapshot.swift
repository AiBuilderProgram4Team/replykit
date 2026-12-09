import CoreGraphics
import Foundation

enum ContextSpeaker: String, Encodable {
    case me = "self"
    case other
    case unknown
}

struct ContextMessage: Encodable, Equatable {
    let id: UUID
    let speaker: ContextSpeaker
    let text: String
    let order: Int
    let sourceRef: String
    let bounds: CGRect

    private enum CodingKeys: String, CodingKey {
        case id, speaker, text, order
        case sourceRef = "source_ref"
    }
}

struct ContextSnapshot: Encodable, Equatable {
    static let maxMessages = 200

    let conversationID: UUID
    let sessionID: UUID
    let version: Int
    let draftVersion: Int
    let observedAt: String
    let messages: [ContextMessage]
    let draft: String
    let historyComplete = false
    let recipientVerified = false

    init?(
        conversationID: UUID, sessionID: UUID, version: Int, draftVersion: Int,
        observedAt: Date, messages: [ContextMessage], draft: String
    ) {
        guard version >= 0, draftVersion >= 0, draft.unicodeScalars.count <= 8_000,
              (-62_135_596_800.0..<253_402_300_800.0).contains(observedAt.timeIntervalSince1970),
              (1...Self.maxMessages).contains(messages.count),
              messages.reduce(0, { $0 + $1.text.utf8.count }) <= 32_768
        else { return nil }
        let timestamp = observedAt.ISO8601Format()
        guard timestamp.utf8.count == 20, !timestamp.hasPrefix("0000") else { return nil }

        self.conversationID = conversationID
        self.sessionID = sessionID
        self.version = version
        self.draftVersion = draftVersion
        self.observedAt = timestamp
        self.messages = messages
        self.draft = draft
    }

    private enum CodingKeys: String, CodingKey {
        case conversationID = "conversation_id"
        case sessionID = "session_id"
        case version, messages, draft
        case draftVersion = "draft_version"
        case observedAt = "observed_at"
        case historyComplete = "history_complete"
        case recipientVerified = "recipient_verified"
    }
}
