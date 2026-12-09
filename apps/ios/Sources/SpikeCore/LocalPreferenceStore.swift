import CryptoKit
import Foundation
import SQLite3

struct PreferenceScope: Hashable {
    let ownerID: UUID
    let conversationID: UUID
}

struct PreferenceConsent: Equatable {
    let scope: PreferenceScope
    fileprivate let revision: UUID
    fileprivate let grantedAt: Date
    let expiresAt: Date

    fileprivate func isCurrent(at now: Date) -> Bool {
        grantedAt <= now && now < expiresAt
    }
}

struct LocalPreference: Identifiable {
    let id: UUID
    let value: String
    let evidenceID: UUID
    let evidenceNote: String
    let expiresAt: Date
}

final class LocalPreferenceStore {
    enum StoreError: Error, Equatable {
        case invalidInput
        case inactiveConsent
        case missingEvidence
        case missingPreference
        case unreadable
        case databaseFailure
        case unsupportedSchema
    }

    private let database: PreferenceDatabase
    private let key: SymmetricKey

    init(url: URL, key: SymmetricKey) throws {
        guard url.isFileURL, key.bitCount == 256 else { throw StoreError.invalidInput }
        database = try PreferenceDatabase(url: url)
        self.key = key
        try database.exec("PRAGMA foreign_keys = ON; PRAGMA secure_delete = ON")
        try database.transaction { try openSchema() }
    }

    func activeConsent(for scope: PreferenceScope, at now: Date) throws -> PreferenceConsent? {
        try storedConsent(for: scope).flatMap { $0.isCurrent(at: now) ? $0 : nil }
    }

    func optIn(for scope: PreferenceScope, until expiresAt: Date, at now: Date) throws -> PreferenceConsent {
        try checkWindow(from: now, to: expiresAt)
        return try database.transaction {
            if let consent = try storedConsent(for: scope) {
                if consent.isCurrent(at: now) { return consent }
                guard now >= consent.expiresAt else { throw StoreError.inactiveConsent }
                try revoke(consent)
            }
            let consent = PreferenceConsent(scope: scope, revision: UUID(), grantedAt: now, expiresAt: expiresAt)
            let proof = try seal(Data(), using: consentProof(consent))
            try database.execute(
                "INSERT INTO memory_consent VALUES (?, ?, ?, ?, ?, ?)",
                scope.bindings + [.uuid(consent.revision), .date(now), .date(expiresAt), .blob(proof)]
            )
            return consent
        }
    }

    func revoke(_ consent: PreferenceConsent) throws {
        try database.execute(
            "DELETE FROM memory_consent WHERE owner = ? AND conversation = ? AND revision = ?",
            consent.scope.bindings + [.uuid(consent.revision)]
        )
    }

    func addEvidence(_ note: String, for consent: PreferenceConsent, until expiresAt: Date, at now: Date) throws -> UUID {
        try database.transaction {
            try requireActive(consent, at: now)
            return try insertEvidence(note, for: consent, until: expiresAt, at: now)
        }
    }

    func savePreference(
        _ value: String, evidenceID: UUID, for consent: PreferenceConsent, until expiresAt: Date, at now: Date
    ) throws -> UUID {
        try database.transaction {
            try requireActive(consent, at: now)
            return try insertPreference(value, evidenceID: evidenceID, for: consent, until: expiresAt, at: now)
        }
    }

    func savePreference(
        _ value: String, evidenceNote: String, for consent: PreferenceConsent, until expiresAt: Date, at now: Date
    ) throws -> UUID {
        try database.transaction {
            try requireActive(consent, at: now)
            let evidenceID = try insertEvidence(evidenceNote, for: consent, until: expiresAt, at: now)
            return try insertPreference(value, evidenceID: evidenceID, for: consent, until: expiresAt, at: now)
        }
    }

    func preferences(for consent: PreferenceConsent, at now: Date) throws -> [LocalPreference] {
        try database.transaction {
            try requireActive(consent, at: now)
            return try database.query(
                """
                SELECT p.id, p.created_at, p.expires_at, p.payload, e.id, e.created_at, e.expires_at, e.payload
                FROM preference p JOIN evidence e
                ON e.owner = p.owner AND e.conversation = p.conversation AND e.id = p.evidence_id
                WHERE p.owner = ? AND p.conversation = ?
                  AND p.created_at <= ? AND p.expires_at > ? AND e.created_at <= ? AND e.expires_at > ?
                ORDER BY p.created_at, p.id
                """,
                consent.scope.bindings + [.date(now), .date(now), .date(now), .date(now)]
            ) { row in
                let preference = try PreferenceRecord(row: row, firstColumn: 0)
                let evidence = try PreferenceRecord(row: row, firstColumn: 4)
                return LocalPreference(
                    id: preference.id,
                    value: try openText(preference.payload, using: binding(preference, for: consent, evidenceID: evidence.id)),
                    evidenceID: evidence.id,
                    evidenceNote: try openText(evidence.payload, using: binding(evidence, for: consent)),
                    expiresAt: preference.expiresAt
                )
            }
        }
    }

    func correctPreference(_ id: UUID, value: String, for consent: PreferenceConsent, at now: Date) throws {
        try database.transaction {
            try requireActive(consent, at: now)
            let parameters = consent.scope.bindings + [.uuid(id)]
            let records = try database.query(
                """
                SELECT id, created_at, expires_at, payload, evidence_id
                FROM preference WHERE owner = ? AND conversation = ? AND id = ?
                """,
                parameters
            ) { row in
                (try PreferenceRecord(row: row, firstColumn: 0), try row.uuid(at: 4))
            }
            guard let (preference, evidenceID) = records.first,
                  preference.isCurrent(at: now) else { throw StoreError.missingPreference }
            _ = try readableEvidence(evidenceID, for: consent, at: now)
            let context = binding(preference, for: consent, evidenceID: evidenceID)
            _ = try openText(preference.payload, using: context)
            let payload = try seal(textBytes(value), using: context)
            try database.execute(
                "UPDATE preference SET payload = ? WHERE owner = ? AND conversation = ? AND id = ?",
                [.blob(payload)] + parameters
            )
        }
    }

    func deletePreference(_ id: UUID, for consent: PreferenceConsent) throws {
        try database.transaction {
            guard try storedConsent(for: consent.scope) == consent else { return }
            let parameters = consent.scope.bindings + [.uuid(id)]
            let source = try database.query(
                "SELECT evidence_id FROM preference WHERE owner = ? AND conversation = ? AND id = ?",
                parameters
            ) { try $0.uuid(at: 0) }.first
            guard let source else { return }
            try database.execute("DELETE FROM preference WHERE owner = ? AND conversation = ? AND id = ?", parameters)
            try database.execute(
                """
                DELETE FROM evidence WHERE owner = ? AND conversation = ? AND id = ?
                  AND NOT EXISTS (SELECT 1 FROM preference p WHERE p.owner = evidence.owner
                    AND p.conversation = evidence.conversation AND p.evidence_id = evidence.id)
                """,
                consent.scope.bindings + [.uuid(source)]
            )
        }
    }

    func deleteEvidence(_ id: UUID, for consent: PreferenceConsent) throws {
        try database.transaction {
            guard try storedConsent(for: consent.scope) == consent else { return }
            try database.execute(
                "DELETE FROM evidence WHERE owner = ? AND conversation = ? AND id = ?",
                consent.scope.bindings + [.uuid(id)]
            )
        }
    }

    func purgeExpired(at now: Date) throws {
        guard now.timeIntervalSinceReferenceDate.isFinite else { throw StoreError.invalidInput }
        try database.transaction {
            try database.execute("DELETE FROM memory_consent WHERE expires_at <= ?", [.date(now)])
            try database.execute("DELETE FROM evidence WHERE expires_at <= ?", [.date(now)])
            try database.execute("DELETE FROM preference WHERE expires_at <= ?", [.date(now)])
        }
    }

    private func insertEvidence(
        _ note: String, for consent: PreferenceConsent, until expiresAt: Date, at now: Date
    ) throws -> UUID {
        try checkWindow(from: now, to: expiresAt, noLaterThan: consent.expiresAt)
        let record = PreferenceRecord(id: UUID(), createdAt: now, expiresAt: expiresAt, payload: Data())
        let payload = try seal(textBytes(note), using: binding(record, for: consent))
        try database.execute(
            "INSERT INTO evidence VALUES (?, ?, ?, ?, ?, ?)",
            consent.scope.bindings + [.uuid(record.id), .date(now), .date(expiresAt), .blob(payload)]
        )
        return record.id
    }

    private func insertPreference(
        _ value: String, evidenceID: UUID, for consent: PreferenceConsent, until expiresAt: Date, at now: Date
    ) throws -> UUID {
        let evidence = try readableEvidence(evidenceID, for: consent, at: now)
        try checkWindow(from: now, to: expiresAt, noLaterThan: evidence.expiresAt)
        let record = PreferenceRecord(id: UUID(), createdAt: now, expiresAt: expiresAt, payload: Data())
        let payload = try seal(textBytes(value), using: binding(record, for: consent, evidenceID: evidenceID))
        try database.execute(
            "INSERT INTO preference VALUES (?, ?, ?, ?, ?, ?, ?)",
            consent.scope.bindings + [.uuid(record.id), .date(now), .date(expiresAt), .blob(payload), .uuid(evidenceID)]
        )
        return record.id
    }

    private func readableEvidence(_ id: UUID, for consent: PreferenceConsent, at now: Date) throws -> PreferenceRecord {
        let record = try database.query(
            "SELECT id, created_at, expires_at, payload FROM evidence WHERE owner = ? AND conversation = ? AND id = ?",
            consent.scope.bindings + [.uuid(id)]
        ) { try PreferenceRecord(row: $0, firstColumn: 0) }.first
        guard let record, record.isCurrent(at: now) else { throw StoreError.missingEvidence }
        _ = try openText(record.payload, using: binding(record, for: consent))
        return record
    }

    private func storedConsent(for scope: PreferenceScope) throws -> PreferenceConsent? {
        try database.query(
            "SELECT revision, created_at, expires_at, payload FROM memory_consent WHERE owner = ? AND conversation = ?",
            scope.bindings
        ) { row in
            let record = try PreferenceRecord(row: row, firstColumn: 0)
            let consent = PreferenceConsent(
                scope: scope, revision: record.id, grantedAt: record.createdAt, expiresAt: record.expiresAt
            )
            guard try open(record.payload, using: consentProof(consent)).isEmpty else { throw StoreError.unreadable }
            return consent
        }.first
    }

    private func requireActive(_ consent: PreferenceConsent, at now: Date) throws {
        guard try activeConsent(for: consent.scope, at: now) == consent else { throw StoreError.inactiveConsent }
    }

    private func checkWindow(from start: Date, to end: Date, noLaterThan limit: Date = .distantFuture) throws {
        guard start.timeIntervalSinceReferenceDate.isFinite, end.timeIntervalSinceReferenceDate.isFinite,
              start < end, end <= limit else { throw StoreError.invalidInput }
    }

    private func textBytes(_ text: String) throws -> Data {
        guard text.utf8.count <= 8_192, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw StoreError.invalidInput
        }
        return Data(text.utf8)
    }

    private func consentProof(_ consent: PreferenceConsent) -> Data {
        Data([
            "consent-v1", consent.scope.ownerID.uuidString, consent.scope.conversationID.uuidString,
            consent.revision.uuidString, consent.grantedAt.authenticationValue, consent.expiresAt.authenticationValue
        ].joined(separator: "\n").utf8)
    }

    private func binding(_ record: PreferenceRecord, for consent: PreferenceConsent, evidenceID: UUID? = nil) -> Data {
        Data([
            evidenceID == nil ? "evidence-v1" : "preference-v1",
            consent.scope.ownerID.uuidString, consent.scope.conversationID.uuidString, consent.revision.uuidString,
            record.id.uuidString, record.createdAt.authenticationValue, record.expiresAt.authenticationValue,
            evidenceID?.uuidString ?? ""
        ].joined(separator: "\n").utf8)
    }

    private func seal(_ bytes: Data, using context: Data) throws -> Data {
        guard let payload = try? AES.GCM.seal(bytes, using: key, authenticating: context).combined else {
            throw StoreError.unreadable
        }
        return payload
    }

    private func open(_ payload: Data, using context: Data) throws -> Data {
        guard let box = try? AES.GCM.SealedBox(combined: payload),
              let bytes = try? AES.GCM.open(box, using: key, authenticating: context) else {
            throw StoreError.unreadable
        }
        return bytes
    }

    private func openText(_ payload: Data, using context: Data) throws -> String {
        let bytes = try open(payload, using: context)
        guard let text = String(data: bytes, encoding: .utf8) else { throw StoreError.unreadable }
        return text
    }

    private func openSchema() throws {
        let version = try database.query("PRAGMA user_version") { $0.integer(at: 0) }.first
        let keyProof = Data("local-preference-store-key-v1".utf8)
        switch version {
        case 0:
            let tables = try database.query("SELECT 1 FROM sqlite_schema WHERE name NOT GLOB 'sqlite_*' LIMIT 1") {
                $0.integer(at: 0)
            }
            guard tables.isEmpty else { throw StoreError.unsupportedSchema }
            try database.exec(Self.schema)
            try database.execute("INSERT INTO store_key VALUES (1, ?)", [.blob(try seal(Data(), using: keyProof))])
            try database.exec("PRAGMA user_version = 1")
        case 1:
            guard let payload = try database.query("SELECT payload FROM store_key WHERE id = 1", row: {
                try $0.blob(at: 0)
            }).first,
                  try open(payload, using: keyProof).isEmpty else { throw StoreError.unreadable }
        default:
            throw StoreError.unsupportedSchema
        }
    }

    private static let schema = """
        CREATE TABLE store_key (
            id INTEGER PRIMARY KEY CHECK (id = 1), payload BLOB NOT NULL
        );
        CREATE TABLE memory_consent (
            owner TEXT NOT NULL, conversation TEXT NOT NULL, revision TEXT NOT NULL,
            created_at REAL NOT NULL, expires_at REAL NOT NULL CHECK (expires_at > created_at), payload BLOB NOT NULL,
            PRIMARY KEY (owner, conversation)
        ) WITHOUT ROWID;
        CREATE TABLE evidence (
            owner TEXT NOT NULL, conversation TEXT NOT NULL, id TEXT NOT NULL,
            created_at REAL NOT NULL, expires_at REAL NOT NULL CHECK (expires_at > created_at), payload BLOB NOT NULL,
            PRIMARY KEY (owner, conversation, id),
            FOREIGN KEY (owner, conversation) REFERENCES memory_consent ON DELETE CASCADE
        ) WITHOUT ROWID;
        CREATE TABLE preference (
            owner TEXT NOT NULL, conversation TEXT NOT NULL, id TEXT NOT NULL,
            created_at REAL NOT NULL, expires_at REAL NOT NULL CHECK (expires_at > created_at), payload BLOB NOT NULL,
            evidence_id TEXT NOT NULL, PRIMARY KEY (owner, conversation, id),
            FOREIGN KEY (owner, conversation, evidence_id) REFERENCES evidence ON DELETE CASCADE
        ) WITHOUT ROWID;
        CREATE INDEX preference_evidence ON preference (owner, conversation, evidence_id);
        """
}

private struct PreferenceRecord {
    let id: UUID
    let createdAt: Date
    let expiresAt: Date
    let payload: Data

    init(id: UUID, createdAt: Date, expiresAt: Date, payload: Data) {
        self.id = id
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.payload = payload
    }

    init(row: PreferenceDatabase.Row, firstColumn: Int32) throws {
        id = try row.uuid(at: firstColumn)
        createdAt = try row.date(at: firstColumn + 1)
        expiresAt = try row.date(at: firstColumn + 2)
        payload = try row.blob(at: firstColumn + 3)
        guard createdAt < expiresAt else { throw LocalPreferenceStore.StoreError.unreadable }
    }

    func isCurrent(at now: Date) -> Bool {
        createdAt <= now && now < expiresAt
    }
}

private extension Date {
    var authenticationValue: String {
        let seconds = timeIntervalSinceReferenceDate
        return String((seconds == 0 ? 0 : seconds).bitPattern, radix: 16)
    }
}

private extension PreferenceScope {
    var bindings: [PreferenceDatabase.Value] {
        [.uuid(ownerID), .uuid(conversationID)]
    }
}

private final class PreferenceDatabase {
    typealias StoreError = LocalPreferenceStore.StoreError

    enum Value {
        case uuid(UUID)
        case date(Date)
        case blob(Data)
    }

    struct Row {
        fileprivate let statement: OpaquePointer

        func integer(at index: Int32) -> Int64 {
            sqlite3_column_int64(statement, index)
        }

        func uuid(at index: Int32) throws -> UUID {
            guard sqlite3_column_type(statement, index) == SQLITE_TEXT,
                  sqlite3_column_bytes(statement, index) == 36,
                  let text = sqlite3_column_text(statement, index),
                  let id = UUID(uuidString: String(cString: text)) else { throw StoreError.unreadable }
            return id
        }

        func date(at index: Int32) throws -> Date {
            let storageType = sqlite3_column_type(statement, index)
            let seconds = sqlite3_column_double(statement, index)
            guard storageType == SQLITE_FLOAT || storageType == SQLITE_INTEGER,
                  seconds.isFinite else { throw StoreError.unreadable }
            return Date(timeIntervalSinceReferenceDate: seconds)
        }

        func blob(at index: Int32) throws -> Data {
            let count = Int(sqlite3_column_bytes(statement, index))
            guard sqlite3_column_type(statement, index) == SQLITE_BLOB,
                  (28...8_220).contains(count), let bytes = sqlite3_column_blob(statement, index) else {
                throw StoreError.unreadable
            }
            return Data(bytes: bytes, count: count)
        }
    }

    private let handle: OpaquePointer

    init(url: URL) throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let db else {
            sqlite3_close(db)
            throw StoreError.databaseFailure
        }
        handle = db
        sqlite3_busy_timeout(handle, 2_000)
    }

    deinit {
        sqlite3_close(handle)
    }

    func transaction<T>(_ work: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do {
            let result = try work()
            try exec("COMMIT")
            return result
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    func exec(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw StoreError.databaseFailure }
    }

    func execute(_ sql: String, _ values: [Value]) throws {
        try statement(sql, values) { statement in
            guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.databaseFailure }
        }
    }

    func query<T>(_ sql: String, _ values: [Value] = [], row: (Row) throws -> T) throws -> [T] {
        try statement(sql, values) { statement in
            var rows: [T] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW: rows.append(try row(Row(statement: statement)))
                case SQLITE_DONE: return rows
                default: throw StoreError.databaseFailure
                }
            }
        }
    }

    private func statement<T>(_ sql: String, _ values: [Value], work: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
              let statement, sqlite3_bind_parameter_count(statement) == Int32(values.count) else {
            throw StoreError.databaseFailure
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case let .uuid(id):
                result = sqlite3_bind_text(statement, index, id.uuidString, -1, transient)
            case let .date(date):
                result = sqlite3_bind_double(statement, index, date.timeIntervalSinceReferenceDate)
            case let .blob(data):
                result = data.withUnsafeBytes { bytes in
                    sqlite3_bind_blob(statement, index, bytes.baseAddress, Int32(bytes.count), transient)
                }
            }
            guard result == SQLITE_OK else { throw StoreError.databaseFailure }
        }
        return try work(statement)
    }
}
