import CoreGraphics
import CryptoKit
import Foundation

enum ContextSpeaker: String, Encodable, Sendable {
    case me = "self"
    case other
    case unknown
}

struct ContextSelection {
    let snapshot: ContextSnapshot
    let coverage: ContextCoverage
}

struct ContextCoverage: Encodable {
    static let maximumGapCount = ContextSnapshot.maxMessages + 1

    enum Mode: String, Encodable {
        case manualImport = "manual_import"
        case snapshot, session, live
    }

    enum Certainty: String, Encodable, Sendable {
        case confirmed, unconfirmed
        case ocrUncertain = "ocr_uncertain"
    }

    struct Observation: Encodable {
        let messageID: UUID
        let sourceRef: String
        let certainty: Certainty

        private enum CodingKeys: String, CodingKey {
            case messageID = "message_id"
            case sourceRef = "source_ref"
            case certainty
        }
    }

    enum Gap: Hashable, Encodable, Sendable {
        enum Location: String, Encodable {
            case beforeSelection = "before_selection"
            case afterSelection = "after_selection"
            case betweenMessages = "between_messages"
            case unknown
        }

        enum Reason: String, Encodable, Sendable {
            case outsideSelection = "outside_selection"
            case missingFrames = "missing_frames"
            case uncertainAlignment = "uncertain_alignment"
            case unobserved
        }

        case before(Reason)
        case after(Reason)
        case between(after: UUID, before: UUID, reason: Reason)
        case unknown(Reason)

        var location: Location {
            switch self {
            case .before: .beforeSelection
            case .after: .afterSelection
            case .between: .betweenMessages
            case .unknown: .unknown
            }
        }

        private enum CodingKeys: String, CodingKey {
            case location, reason
            case afterMessageID = "after_message_id"
            case beforeMessageID = "before_message_id"
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(location, forKey: .location)
            switch self {
            case let .before(reason), let .after(reason), let .unknown(reason):
                try values.encode(reason, forKey: .reason)
            case let .between(after, before, reason):
                try values.encode(after, forKey: .afterMessageID)
                try values.encode(before, forKey: .beforeMessageID)
                try values.encode(reason, forKey: .reason)
            }
        }
    }

    let conversationID: UUID
    let sessionID: UUID
    let version: Int
    let sourceMode: Mode
    let historyComplete = false
    let observations: [Observation]
    let gaps: [Gap]
    private let fingerprint: SHA256.Digest
    private let sourceBounds: [CGRect]

    init?(snapshot: ContextSnapshot, sourceMode: Mode, certainties: [UUID: Certainty], gaps: [Gap]) {
        let messages = snapshot.messages
        guard certainties.count == messages.count, Set(messages.map(\.id)).count == messages.count,
              messages.enumerated().allSatisfy({ order, message in
                  message.order == order && (1...256).contains(message.sourceRef.utf8.count)
                      && !message.sourceRef.contains(where: { $0.isWhitespace })
              }),
              (1...Self.maximumGapCount).contains(gaps.count), Set(gaps).count == gaps.count,
              let fingerprint = Self.fingerprint(of: snapshot)
        else { return nil }
        let positions = Dictionary(uniqueKeysWithValues: messages.enumerated().map { ($1.id, $0) })
        guard gaps.allSatisfy({ gap in
            guard case let .between(after, before, _) = gap else { return true }
            guard let start = positions[after], let end = positions[before] else { return false }
            return start + 1 == end
        }) else { return nil }
        let observations = messages.compactMap { message in
            certainties[message.id].map {
                Observation(messageID: message.id, sourceRef: message.sourceRef, certainty: $0)
            }
        }
        guard observations.count == messages.count else { return nil }
        self.conversationID = snapshot.conversationID
        self.sessionID = snapshot.sessionID
        self.version = snapshot.version
        self.sourceMode = sourceMode
        self.observations = observations
        self.gaps = gaps
        self.fingerprint = fingerprint
        sourceBounds = messages.map(\.bounds)
    }

    func matches(_ snapshot: ContextSnapshot) -> Bool {
        Self.fingerprint(of: snapshot) == fingerprint && snapshot.messages.map(\.bounds) == sourceBounds
    }

    private static func fingerprint(of snapshot: ContextSnapshot) -> SHA256.Digest? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(snapshot)).map { SHA256.hash(data: $0) }
    }

    private enum CodingKeys: String, CodingKey {
        case conversationID = "conversation_id"
        case sessionID = "session_id"
        case sourceMode = "source_mode"
        case historyComplete = "history_complete"
        case version, observations, gaps
    }
}

struct ContextMessage: Encodable, Equatable, Sendable {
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
