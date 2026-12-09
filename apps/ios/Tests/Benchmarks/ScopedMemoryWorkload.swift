import CryptoKit
import Foundation
import SQLite3

@main
struct ScopedMemoryWorkload {
    private enum Failure: Error { case incorrectResults, databaseFailure, invalidArguments }

    private static let sampleCount = 31
    private static let base = Date(timeIntervalSince1970: 1_800_000_000)
    private static let queryTime = base.addingTimeInterval(86_400)
    private static let end = base.addingTimeInterval(2 * 86_400)

    static func main() throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard arguments.isEmpty || arguments == ["--metadata-index"] else { throw Failure.invalidArguments }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ReplyKitMemoryWorkload-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        print("metadata_index\tactive_rows\tother_scope_rows\tsqlite_bytes\tsamples\tquery\tp50_ms\tp95_ms")
        for size in [100, 1_000, 5_000] {
            try run(size: size, url: root.appendingPathComponent("synthetic-\(size).sqlite"), metadataIndex: !arguments.isEmpty)
        }
    }

    private static func run(size: Int, url: URL, metadataIndex: Bool) throws {
        let key = SymmetricKey(size: .bits256)
        let scope = PreferenceScope(ownerID: UUID(), conversationID: UUID())
        let otherScopes = [
            PreferenceScope(ownerID: scope.ownerID, conversationID: UUID()),
            PreferenceScope(ownerID: UUID(), conversationID: scope.conversationID),
        ]
        let seed = try LocalPreferenceStore(url: url, key: key)
        let consent = try seed.optIn(for: scope, until: end, at: base)
        let description = String(repeating: " 比較回覆的語氣並確認時間。 ", count: 4)
        let note = String(repeating: " Confirm the requested meeting window and allow the other person time to respond.", count: 2)
        var expectedIDs: [UUID] = []
        for index in 0..<size {
            let source = index == 0 ? "SYNTHETIC oldest-evidence " + note : note
            expectedIDs.append(try seed.savePreference("SYNTHETIC shared-reply \(index)" + description, evidenceNote: source,
                                                       for: consent, until: end, at: base.addingTimeInterval(Double(index))))
        }
        for otherScope in otherScopes {
            let otherConsent = try seed.optIn(for: otherScope, until: end, at: base)
            for _ in 0..<(size / 5) {
                _ = try seed.savePreference("SYNTHETIC cross-scope-only" + description, evidenceNote: note,
                                            for: otherConsent, until: end, at: base)
            }
            guard try seed.retrievePreferences(matching: "cross-scope-only", for: otherConsent, at: queryTime).count == 20
            else { throw Failure.incorrectResults }
        }
        _ = try seed.savePreference("SYNTHETIC expired-preference", evidenceNote: "SYNTHETIC expiry fixture",
                                    for: consent, until: base.addingTimeInterval(1), at: base)

        if metadataIndex { try installMetadataIndex(at: url) }
        let store = try LocalPreferenceStore(url: url, key: key)
        guard try store.retrievePreferences(matching: "expired-preference", for: consent, at: queryTime).isEmpty
        else { throw Failure.incorrectResults }
        let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let queries: [(name: String, term: String, ids: [UUID], field: LocalPreferenceMatch.Field)] = [
            ("newest_20", "SHARED-REPLY", Array(expectedIDs.suffix(20).reversed()), .preference),
            ("oldest_evidence", "OLDEST-EVIDENCE", Array(expectedIDs.prefix(1)), .evidence),
            ("cross_scope_miss", "cross-scope-only", [], .preference),
        ]
        for query in queries {
            var samples: [Double] = []
            for iteration in 0..<(sampleCount + 5) {
                let start = ContinuousClock.now
                let matches = try store.retrievePreferences(matching: query.term, for: consent, at: queryTime)
                let elapsed = ContinuousClock.now - start
                guard matches.map(\.preference.id) == query.ids,
                      matches.allSatisfy({ $0.scope == scope && $0.field == query.field })
                else { throw Failure.incorrectResults }
                if iteration >= 5 {
                    let parts = elapsed.components
                    samples.append(Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15)
                }
            }
            let sorted = samples.sorted()
            let p50 = sorted[Int(ceil(Double(sampleCount) * 0.50)) - 1]
            let p95 = sorted[Int(ceil(Double(sampleCount) * 0.95)) - 1]
            print("\(metadataIndex)\t\(size)\t\(size * 2 / 5)\t\(bytes)\t\(sampleCount)\t\(query.name)\t\(String(format: "%.3f", p50))\t\(String(format: "%.3f", p95))")
        }
    }

    private static func installMetadataIndex(at url: URL) throws {
        var connection: OpaquePointer?
        defer { sqlite3_close(connection) }
        guard sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              sqlite3_exec(connection, "CREATE INDEX preference_recent ON preference (owner, conversation, created_at DESC, id DESC)",
                           nil, nil, nil) == SQLITE_OK
        else { throw Failure.databaseFailure }
    }
}
