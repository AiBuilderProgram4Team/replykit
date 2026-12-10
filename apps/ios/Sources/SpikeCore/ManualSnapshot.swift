import Foundation

struct ManualSnapshot: Codable, Equatable {
    static let lifetime: TimeInterval = 300
    static let maxTextBytes = 8_192

    let text: String
    let createdAt: Date
    let revision: UUID?

    init(text: String, createdAt: Date, revision: UUID? = UUID()) {
        self.text = text
        self.createdAt = createdAt
        self.revision = revision
    }

    var expiresAt: Date { createdAt.addingTimeInterval(Self.lifetime) }

    var previewText: String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let preview = line.prefix(28)
        return preview.count < line.count ? preview + "…" : String(preview)
    }

    var containsValidText: Bool {
        text.utf8.count <= Self.maxTextBytes
            && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func isCurrent(at now: Date) -> Bool {
        createdAt <= now && now < expiresAt
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision && lhs.createdAt == rhs.createdAt && lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }

    func context(at now: Date) -> ContextSnapshot? {
        guard let revision, containsValidText, isCurrent(at: now) else { return nil }
        let message = ContextMessage(
            id: revision, speaker: .unknown, text: text, order: 0,
            sourceRef: "manual:\(revision.uuidString)", bounds: .null
        )
        return ContextSnapshot(
            conversationID: revision, sessionID: revision, version: 0, draftVersion: 0,
            observedAt: createdAt, messages: [message], draft: ""
        )
    }
}
