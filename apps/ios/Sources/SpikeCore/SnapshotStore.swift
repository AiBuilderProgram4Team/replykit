import Foundation

struct ManualSnapshot: Codable {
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
    private static let maxFileBytes = 65_536

    enum StagingError: Error {
        case invalidText
    }

    private let container: URL

    init(container: URL) {
        self.container = container
    }

    private var file: URL { container.appendingPathComponent("Library/Caches/manual-context.json") }
    private var legacyFile: URL { container.appendingPathComponent("manual-context.json") }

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
        #if os(iOS)
        try data.write(to: file, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: file, options: .atomic)
        #endif
    }

    func read(at now: Date) throws -> ManualSnapshot? {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: file)
        } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
            return nil
        }
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: Self.maxFileBytes + 1),
              data.count <= Self.maxFileBytes,
              let snapshot = try? JSONDecoder().decode(ManualSnapshot.self, from: data),
              snapshot.containsValidText,
              snapshot.isCurrent(at: now)
        else { return nil }
        return snapshot
    }

    func revoke() throws {
        try removeIfPresent(file)
        try removeIfPresent(legacyFile)
    }

    private func removeIfPresent(_ file: URL) throws {
        do {
            try FileManager.default.removeItem(at: file)
        } catch CocoaError.fileNoSuchFile {
            return
        }
    }
}
