import CryptoKit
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

struct SnapshotStore {
    static let appGroup = "group.local.communication.spike"
    static let modelScopeDidChange = Notification.Name("ReplyKit.modelScopeDidChange")
    private static let maxFileBytes = 65_536
    private static let maxModelFileBytes = 16_384

    enum StagingError: Error {
        case invalidText
    }

    enum ModelReplyError: Error {
        case staleContext, invalidReplies
    }

    private struct ModelReplyScope: Codable, Equatable {
        let revision: UUID
        let createdAt: Date
        let textDigest: Data

        init?(_ snapshot: ManualSnapshot, at now: Date) {
            guard let revision = snapshot.revision, snapshot.containsValidText, snapshot.isCurrent(at: now) else {
                return nil
            }
            self.revision = revision
            createdAt = snapshot.createdAt
            textDigest = Data(SHA256.hash(data: Data(snapshot.text.utf8)))
        }
    }

    private struct ModelPreview: Codable {
        let scope: ModelReplyScope
        let replies: [OfflineReply]
    }

    private let container: URL

    init(container: URL) {
        self.container = container
    }

    private var file: URL { container.appendingPathComponent("Library/Caches/manual-context.json") }
    private var legacyFile: URL { container.appendingPathComponent("manual-context.json") }
    private var modelFile: URL { container.appendingPathComponent("Library/Caches/model-replies.json") }

    static func appGroupStore() -> Self? {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroup
        ).map(Self.init(container:))
    }

    func stage(_ text: String, at now: Date) throws {
        let snapshot = ManualSnapshot(text: text, createdAt: now)
        guard snapshot.containsValidText else { throw StagingError.invalidText }
        let data = try JSONEncoder().encode(snapshot)
        try removeIfPresent(legacyFile)
        try removeIfPresent(modelFile)
        try writeProtected(data, to: file)
        NotificationCenter.default.post(name: Self.modelScopeDidChange, object: nil)
    }

    func read(at now: Date) throws -> ManualSnapshot? {
        guard let data = try readBounded(file, limit: Self.maxFileBytes),
              let snapshot = try? JSONDecoder().decode(ManualSnapshot.self, from: data),
              snapshot.containsValidText,
              snapshot.isCurrent(at: now)
        else { return nil }
        return snapshot
    }

    func saveModelReplies(_ replies: [OfflineReply], for snapshot: ManualSnapshot, at now: Date) throws {
        guard let scope = ModelReplyScope(snapshot, at: now), try read(at: now) == snapshot else {
            throw ModelReplyError.staleContext
        }
        guard OfflineReply.isValidModelPair(replies) else { throw ModelReplyError.invalidReplies }
        let data = try JSONEncoder().encode(ModelPreview(scope: scope, replies: replies))
        guard data.count <= Self.maxModelFileBytes else { throw ModelReplyError.invalidReplies }
        try writeProtected(data, to: modelFile)
    }

    func modelReplies(for snapshot: ManualSnapshot, at now: Date) throws -> [OfflineReply]? {
        guard let scope = ModelReplyScope(snapshot, at: now),
              let data = try readBounded(modelFile, limit: Self.maxModelFileBytes),
              let preview = try? JSONDecoder().decode(ModelPreview.self, from: data),
              preview.scope == scope, OfflineReply.isValidModelPair(preview.replies),
              try read(at: now) == snapshot
        else { return nil }
        return preview.replies
    }

    func clearModelReplies() throws {
        try removeIfPresent(modelFile)
        NotificationCenter.default.post(name: Self.modelScopeDidChange, object: nil)
    }

    func revoke() throws {
        try removeIfPresent(file)
        defer { NotificationCenter.default.post(name: Self.modelScopeDidChange, object: nil) }
        try removeIfPresent(modelFile)
        try removeIfPresent(legacyFile)
    }

    private func readBounded(_ url: URL, limit: Int) throws -> Data? {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
            return nil
        }
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return data
    }

    private func writeProtected(_ data: Data, to url: URL) throws {
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }

    private func removeIfPresent(_ file: URL) throws {
        do {
            try FileManager.default.removeItem(at: file)
        } catch CocoaError.fileNoSuchFile {
            return
        }
    }
}
