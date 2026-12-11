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

struct LocalPerson: Identifiable, Equatable {
    let scope: PreferenceScope
    fileprivate let revision: UUID
    fileprivate let consentRevision: UUID?
    let name: String
    let organizesMemory: Bool
    let savesCopies: Bool

    var id: UUID { scope.conversationID }
}

struct PersonMemory: Identifiable, Equatable {
    enum Source: String, Codable, Sendable {
        case text, imageText, confirmedScreenshot, copiedReply

        fileprivate var needsObservationReview: Bool { self == .text || self == .imageText }
    }

    fileprivate struct Content: Codable, Equatable {
        let source: Source
        let observations: [MemoryObservation]
        var confirmations: [Int: Date]? = nil
        var categoryOverrides: [Int: MemoryObservation.Category]? = nil
    }

    let id: UUID
    let recordedAt: Date
    fileprivate let content: Content
    var source: Source { content.source }

    var observations: [MemoryObservation] {
        guard let overrides = content.categoryOverrides else { return content.observations }
        return content.observations.enumerated().map { position, observation in
            guard let category = overrides[position] else { return observation }
            return .init(category: category, summary: observation.summary, quotation: observation.quotation)
        }
    }
}

struct PersonMemoryQuery: Equatable {
    let keyword: String
    let category: MemoryObservation.Category?
    let confirmedOnly: Bool

    init?(keyword: String, category: MemoryObservation.Category?, confirmedOnly: Bool = false) {
        guard keyword.utf8.count <= 8_192,
              keyword.unicodeScalars.allSatisfy({ $0.properties.generalCategory != .control })
        else { return nil }
        self.keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        self.category = category
        self.confirmedOnly = confirmedOnly
    }
}

struct PersonMemoryObservationReview {
    fileprivate let personRevision: UUID
    fileprivate let consent: PreferenceConsent
    fileprivate let recordID: UUID
    fileprivate let recordRevision: SHA256.Digest
    fileprivate let position: Int
    fileprivate let reviewedAt: Date
}

struct ConfirmedPersonObservation {
    let observation: MemoryObservation
    let source: PersonMemory.Source
    let recordedAt: Date
    let confirmedAt: Date
    let expiresAt: Date

    func followUp(in language: OfflineResponseLanguage) -> String {
        switch (language, observation.category) {
        case (.english, .plan): "Is our earlier plan still good for you?"
        case (.english, .preference): "Would you still prefer what we discussed earlier?"
        case (.english, .boundary): "Does the boundary we discussed still work for you?"
        case (.english, _): "Is there anything from our earlier conversation you'd like to revisit?"
        case (.traditionalChinese, .plan): "我們之前談的安排，現在還適合你嗎？"
        case (.traditionalChinese, .preference): "你現在還偏好我們之前聊的做法嗎？"
        case (.traditionalChinese, .boundary): "我們之前談的界線，現在還適合你嗎？"
        case (.traditionalChinese, _): "我們之前聊的內容，有沒有哪部分你想再談談？"
        }
    }
}

struct PersonMemoryMatch: Identifiable {
    struct Observation {
        enum Field { case summary, quotation }

        let observation: MemoryObservation
        let field: Field?
        let confirmedAt: Date?
        let review: PersonMemoryObservationReview?
    }

    let id: UUID
    let source: PersonMemory.Source
    let recordedAt: Date
    let observations: [Observation]
}

struct PersonMemoryReviewSnapshot {
    enum Selection: Equatable {
        case all
        case category(MemoryObservation.Category)
        case record(UUID)
    }

    struct Evidence: Equatable {
        let recordID: UUID
        let observationPosition: Int?
        let source: PersonMemory.Source
        let recordedAt: Date
        let text: String
        fileprivate let revision: SHA256.Digest
    }

    let selection: Selection
    let evidence: [Evidence]
    let expiresAt: Date
    fileprivate let preparedAt: Date
    fileprivate let personRevision: UUID
    fileprivate let consent: PreferenceConsent
}

struct PersonMemoryPage {
    struct Cursor {
        fileprivate let scope: PreferenceScope
        fileprivate let personRevision: UUID
        fileprivate let consentRevision: UUID
        fileprivate let query: PersonMemoryQuery
        fileprivate let id: UUID
        fileprivate let recordedAt: Date
    }

    let entries: [PersonMemoryMatch]
    let next: Cursor?
}

struct LocalPreference: Encodable, Identifiable {
    private enum CodingKeys: String, CodingKey {
        case id, value, evidenceID, evidenceNote, evidenceRecordedAt, expiresAt
    }

    let id: UUID
    let value: String
    let evidenceID: UUID
    let evidenceNote: String
    let evidenceRecordedAt: Date
    let expiresAt: Date
    fileprivate let revision: SHA256.Digest
}

struct LocalPreferenceConflict: Identifiable {
    struct ID: Hashable {
        let first: UUID
        let second: UUID
    }

    let first: LocalPreference
    let second: LocalPreference
    let recordedAt: Date
    fileprivate let consent: PreferenceConsent
    fileprivate let revision: SHA256.Digest

    var id: ID { ID(first: first.id, second: second.id) }
    var expiresAt: Date { min(first.expiresAt, second.expiresAt) }
}

struct LocalPreferenceConflictPage {
    let conflicts: [LocalPreferenceConflict]
    let next: LocalPreferenceConflict?
}

struct PreferenceEvidenceReview {
    enum Removal {
        case preferenceOnly
        case evidenceAndDependents
    }

    fileprivate let consent: PreferenceConsent
    fileprivate let preferenceID: UUID
    fileprivate let evidenceID: UUID
    fileprivate let revisions: [UUID: SHA256.Digest]

    var preferenceCount: Int { revisions.count }
}

struct LocalPreferenceMatch {
    enum Field: Equatable {
        case preference
        case evidence
    }

    let scope: PreferenceScope
    let preference: LocalPreference
    let field: Field
}

struct LocalCommunicationGoal: Identifiable {
    struct ID: Hashable {
        let rawValue: UUID
    }

    enum Source: String, Codable {
        case userDeclared
    }

    let id: ID
    let scope: PreferenceScope
    let value: String
    let source: Source
    let evidenceID: UUID
    let evidenceNote: String
    let evidenceRecordedAt: Date
    let expiresAt: Date
}

struct LocalCommunicationGoalMatch {
    enum Field: Equatable {
        case goal
        case evidence
    }

    let goal: LocalCommunicationGoal
    let field: Field
}

final class LocalPreferenceStore {
    static let recentCommunicationGoalLimit = 20

    private struct PreferenceExport: Encodable {
        let format = "replykit-preferences/v1"
        let conversationID: UUID
        let preferences: [LocalPreference]
    }

    private struct PersonMemoryExport: Encodable {
        struct Record: Encodable {
            struct Observation: Encodable {
                let category: MemoryObservation.Category
                let summary: String
                let quotation: String
                let confirmedAt: Date?
            }

            let id: UUID
            let source: PersonMemory.Source
            let recordedAt: Date
            let expiresAt: Date
            let observations: [Observation]
        }

        let format = "replykit-person-memory/v1"
        let personID: UUID
        let records: [Record]
    }

    private struct CommunicationGoalExport: Encodable {
        struct Entry: Encodable {
            let id: UUID
            let value: String
            let source: LocalCommunicationGoal.Source
            let evidenceID: UUID
            let evidenceNote: String
            let evidenceRecordedAt: Date
            let expiresAt: Date

            init(_ goal: LocalCommunicationGoal) {
                id = goal.id.rawValue
                value = goal.value
                source = goal.source
                evidenceID = goal.evidenceID
                evidenceNote = goal.evidenceNote
                evidenceRecordedAt = goal.evidenceRecordedAt
                expiresAt = goal.expiresAt
            }
        }

        let format = "replykit-communication-goals/v1"
        let conversationID: UUID
        let goals: [Entry]
    }

    private struct GoalPayload: Codable {
        let value: String
        let source: LocalCommunicationGoal.Source
        let evidenceID: UUID
        let evidenceNote: String
        let evidenceRecordedAt: Date
    }

    private struct PersonProfile: Codable {
        let name: String
        let organizesMemory: Bool
        let savesCopies: Bool
        let consentRevision: UUID?
    }

    enum StoreError: Error, Equatable {
        case invalidInput
        case inactiveConsent
        case missingEvidence
        case missingPreference
        case stalePreference
        case stalePersonMemory
        case personMemoryReviewTooLarge
        case exportTooLarge
        case staleConflict
        case missingGoal
        case staleGoal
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
        try database.transaction { try grantConsent(for: scope, until: expiresAt, at: now) }
    }

    private func grantConsent(for scope: PreferenceScope, until expiresAt: Date, at now: Date) throws -> PreferenceConsent {
        try checkWindow(from: now, to: expiresAt)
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

    func revoke(_ consent: PreferenceConsent) throws {
        try database.execute(
            "DELETE FROM memory_consent WHERE owner = ? AND conversation = ? AND revision = ?",
            consent.scope.bindings + [.uuid(consent.revision)]
        )
    }

    func createPerson(_ name: String, ownerID: UUID) throws -> LocalPerson {
        guard let name = ScreenshotPersonUpdate.normalizedPersonName(name) else { throw StoreError.invalidInput }
        let scope = PreferenceScope(ownerID: ownerID, conversationID: UUID())
        let revision = UUID()
        let profile = PersonProfile(name: name, organizesMemory: false, savesCopies: false, consentRevision: nil)
        return try insertPerson(profile, scope: scope, revision: revision)
    }

    private func insertPerson(_ profile: PersonProfile, scope: PreferenceScope, revision: UUID) throws -> LocalPerson {
        try database.execute("INSERT INTO local_person VALUES (?, ?, ?, ?)",
                             scope.bindings + [.uuid(revision), .blob(try protect(profile, scope, revision))])
        return person(scope, revision, profile)
    }

    func people(ownerID: UUID) throws -> [LocalPerson] {
        try database.query("SELECT conversation, revision, payload FROM local_person WHERE owner = ?", [.uuid(ownerID)]) {
            let scope = PreferenceScope(ownerID: ownerID, conversationID: try $0.uuid(at: 0))
            return try openPerson(scope, revision: $0.uuid(at: 1), payload: $0.blob(at: 2))
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func updatePerson(_ current: LocalPerson, organizesMemory: Bool, savesCopies: Bool, at now: Date) throws -> LocalPerson {
        try database.transaction {
            try requirePerson(current)
            let approved: PreferenceConsent?
            if organizesMemory || savesCopies {
                approved = try grantConsent(for: current.scope, until: now.addingTimeInterval(7 * 86_400), at: now)
            } else {
                approved = nil
            }
            let revision = UUID()
            let profile = PersonProfile(name: current.name, organizesMemory: organizesMemory, savesCopies: savesCopies,
                                        consentRevision: approved?.revision)
            try database.execute("UPDATE local_person SET revision = ?, payload = ? WHERE owner = ? AND conversation = ?",
                                 [.uuid(revision), .blob(try protect(profile, current.scope, revision))] + current.scope.bindings)
            return person(current.scope, revision, profile)
        }
    }

    func personConsent(for person: LocalPerson, at now: Date) throws -> PreferenceConsent? {
        guard let consent = try activeConsent(for: person.scope, at: now),
              person.consentRevision == consent.revision else { return nil }
        return consent
    }

    func screenshotMemoryGrant(for person: LocalPerson, label: String, at now: Date) throws -> ScreenshotPersonGrant? {
        try requirePerson(person)
        guard person.organizesMemory, let consent = try personConsent(for: person, at: now) else { return nil }
        return .init(id: person.id, revision: person.revision, label: label, expiresAt: consent.expiresAt)
    }

    func importScreenshotMemory(_ update: ScreenshotPersonUpdate, for person: LocalPerson, at now: Date) throws {
        guard update.hasValidContent else { throw StoreError.invalidInput }
        try database.transaction {
            guard let grant = try screenshotMemoryGrant(for: person, label: person.name, at: now),
                  update.matches(grant, at: now),
                  let consent = try personConsent(for: person, at: now), consent.grantedAt <= update.recordedAt
            else { throw StoreError.inactiveConsent }
            let receipt = screenshotReceipt(for: update, ownerID: person.scope.ownerID)
            guard try !alreadyImported(receipt, at: now) else { return }
            if let excerpt = update.confirmedExcerpt {
                try writeConfirmedScreenshot(update.id, excerpt: excerpt, for: person, consent: consent, recordedAt: update.recordedAt)
            } else {
                let evidence = update.observations.map(\.quotation).joined(separator: "\n")
                try requireOrganizedMemory(source: .imageText, text: evidence, observations: update.observations, for: person)
                try writePersonMemory(update.id, .init(source: .imageText, observations: update.observations),
                                      for: person, consent: consent, recordedAt: now)
            }
            try rememberScreenshotImport(receipt, expiresAt: update.expiresAt)
        }
    }

    func importScreenshotPerson(_ update: ScreenshotPersonUpdate, ownerID: UUID, at now: Date) throws {
        guard update.hasValidContent, update.isCurrent(at: now), let excerpt = update.confirmedExcerpt,
              let suppliedName = update.newPersonName, let name = ScreenshotPersonUpdate.normalizedPersonName(suppliedName)
        else { throw StoreError.invalidInput }
        try database.transaction {
            let receipt = screenshotReceipt(for: update, ownerID: ownerID)
            guard try !alreadyImported(receipt, at: now) else { return }
            let scope = PreferenceScope(ownerID: ownerID, conversationID: update.personID)
            let occupied = try database.query("SELECT 1 FROM local_person WHERE owner = ? AND conversation = ?", scope.bindings) {
                $0.integer(at: 0)
            }
            guard occupied.isEmpty, try storedConsent(for: scope) == nil else { throw StoreError.inactiveConsent }
            let consent = try grantConsent(for: scope, until: update.recordedAt.addingTimeInterval(7 * 86_400), at: update.recordedAt)
            let profile = PersonProfile(name: name, organizesMemory: true, savesCopies: false, consentRevision: consent.revision)
            let person = try insertPerson(profile, scope: scope, revision: update.revision)
            try writeConfirmedScreenshot(update.id, excerpt: excerpt, for: person, consent: consent, recordedAt: update.recordedAt)
            try rememberScreenshotImport(receipt, expiresAt: update.expiresAt)
        }
    }

    private func screenshotReceipt(for update: ScreenshotPersonUpdate, ownerID: UUID) -> Data {
        let scope = "\(ownerID.uuidString)/\(update.personID.uuidString)"
        let binding = update.newPersonName == nil ? "memory/\(scope)/\(update.id.uuidString)" : "person/\(scope)"
        return Data(HMAC<SHA256>.authenticationCode(for: Data("screenshot-people-v1/\(binding)".utf8), using: key))
    }

    private func alreadyImported(_ receipt: Data, at now: Date) throws -> Bool {
        try database.execute("DELETE FROM screenshot_import_receipt WHERE expires_at <= ?", [.date(now)])
        return try !database.query("SELECT 1 FROM screenshot_import_receipt WHERE id = ?", [.blob(receipt)]) {
            $0.integer(at: 0)
        }.isEmpty
    }

    private func rememberScreenshotImport(_ receipt: Data, expiresAt: Date) throws {
        try database.execute("INSERT INTO screenshot_import_receipt VALUES (?, ?)", [.blob(receipt), .date(expiresAt)])
    }

    private func writeConfirmedScreenshot(_ id: UUID, excerpt: String, for person: LocalPerson,
                                          consent: PreferenceConsent, recordedAt: Date) throws {
        let entry = MemoryObservation(category: .other, summary: excerpt, quotation: "")
        try writePersonMemory(id, .init(source: .confirmedScreenshot, observations: [entry]),
                              for: person, consent: consent, recordedAt: recordedAt)
    }

    func removePerson(_ current: LocalPerson) throws {
        try database.transaction {
            try requirePerson(current)
            try database.execute("DELETE FROM memory_consent WHERE owner = ? AND conversation = ?", current.scope.bindings)
            try database.execute("DELETE FROM local_person WHERE owner = ? AND conversation = ?", current.scope.bindings)
        }
    }

    func saveOrganizedMemory(_ id: UUID, source: PersonMemory.Source, text: String, observations: [MemoryObservation],
                             for person: LocalPerson, consent: PreferenceConsent, at now: Date) throws {
        try requireOrganizedMemory(source: source, text: text, observations: observations, for: person)
        try savePersonMemory(id, .init(source: source, observations: observations), for: person, consent: consent, at: now)
    }

    private func requireOrganizedMemory(source: PersonMemory.Source, text: String, observations: [MemoryObservation],
                                        for person: LocalPerson) throws {
        guard person.organizesMemory, source == .text || source == .imageText, (1...4).contains(observations.count),
              text.utf8.count <= 2_800, observations.allSatisfy({ observation in
                  observation.category != .copiedReply && Self.validMemoryText(observation.summary, limit: 420)
                      && Self.validMemoryText(observation.quotation, limit: 300)
                      && text.range(of: observation.quotation, options: .literal) != nil
              }) else { throw StoreError.invalidInput }
    }

    func saveCopiedReply(_ id: UUID, text: String, for person: LocalPerson, at now: Date) throws {
        guard person.savesCopies, Self.validMemoryText(text, limit: 1_500) else { throw StoreError.invalidInput }
        guard let consent = try personConsent(for: person, at: now) else { throw StoreError.inactiveConsent }
        let observation = MemoryObservation(category: .copiedReply, summary: text, quotation: "")
        try savePersonMemory(id, .init(source: .copiedReply, observations: [observation]), for: person, consent: consent, at: now)
    }

    func personMemory(for person: LocalPerson, at now: Date, limit: Int = 100) throws -> [PersonMemory] {
        guard (1...100).contains(limit) else { throw StoreError.invalidInput }
        return try database.transaction {
            try requirePerson(person)
            guard let consent = try activeConsent(for: person.scope, at: now) else { return [] }
            return try activePersonRecords(for: person.scope, at: now, limit: limit).map {
                try openPersonMemory($0, consent: consent)
            }
        }
    }

    func preparePersonMemoryReview(_ selection: PersonMemoryReviewSnapshot.Selection, for person: LocalPerson,
                                   at now: Date) throws -> PersonMemoryReviewSnapshot {
        try database.transaction {
            try requirePerson(person)
            guard let consent = try activeConsent(for: person.scope, at: now) else { throw StoreError.inactiveConsent }

            let records: [PreferenceRecord]
            if case .record(let id) = selection {
                guard let record = try personMemoryRecord(id, in: person.scope),
                      record.createdAt <= now, now < record.expiresAt else { throw StoreError.stalePersonMemory }
                records = [record]
            } else {
                let limit = 500
                records = try activePersonRecords(for: person.scope, at: now, limit: limit + 1)
                guard records.count <= limit else { throw StoreError.personMemoryReviewTooLarge }
            }

            let category: MemoryObservation.Category?
            if case .category(let selected) = selection { category = selected } else { category = nil }
            var expiresAt = consent.expiresAt
            var evidence: [PersonMemoryReviewSnapshot.Evidence] = []
            for record in records.reversed() {
                let memory = try openPersonMemory(record, consent: consent)
                let revision = SHA256.hash(data: record.payload)
                if memory.source == .confirmedScreenshot, category == nil, let excerpt = memory.observations.first {
                    evidence.append(.init(recordID: record.id, observationPosition: nil, source: memory.source,
                                          recordedAt: memory.recordedAt, text: excerpt.summary, revision: revision))
                    expiresAt = min(expiresAt, record.expiresAt)
                } else if memory.source.needsObservationReview {
                    for (position, observation) in memory.observations.enumerated() {
                        guard let confirmedAt = memory.content.confirmations?[position], confirmedAt <= now,
                              category == nil || category == observation.category else { continue }
                        evidence.append(.init(recordID: record.id, observationPosition: position, source: memory.source,
                                              recordedAt: memory.recordedAt, text: observation.quotation, revision: revision))
                        expiresAt = min(expiresAt, record.expiresAt)
                    }
                }
            }
            return .init(selection: selection, evidence: evidence, expiresAt: expiresAt, preparedAt: now,
                         personRevision: person.revision, consent: consent)
        }
    }

    func validatePersonMemoryReview(_ review: PersonMemoryReviewSnapshot, for person: LocalPerson, at now: Date) throws {
        guard review.consent.scope == person.scope, review.personRevision == person.revision,
              review.preparedAt <= now, now < review.expiresAt else { throw StoreError.stalePersonMemory }
        let current = try preparePersonMemoryReview(review.selection, for: person, at: now)
        guard current.consent == review.consent, current.evidence == review.evidence, current.expiresAt == review.expiresAt
        else { throw StoreError.stalePersonMemory }
    }

    func searchPersonMemory(_ query: PersonMemoryQuery, for person: LocalPerson, at now: Date,
                            after cursor: PersonMemoryPage.Cursor? = nil) throws -> PersonMemoryPage {
        let pageSize = 20
        let matchesKeyword = query.keyword.isEmpty ? nil : try keywordMatcher(query.keyword, limit: pageSize)
        return try database.transaction {
            try requirePerson(person)
            guard let consent = try activeConsent(for: person.scope, at: now) else { return .init(entries: [], next: nil) }
            if let cursor {
                guard cursor.scope == person.scope, cursor.personRevision == person.revision,
                      cursor.consentRevision == consent.revision, cursor.query == query else {
                    throw StoreError.inactiveConsent
                }
            }

            let scanLimit = 100
            let records = try activePersonRecords(for: person.scope, at: now, limit: scanLimit + 1, after: cursor)
            var entries: [PersonMemoryMatch] = []
            for (index, record) in records.prefix(scanLimit).enumerated() {
                let entry = try openPersonMemory(record, consent: consent)
                let revision = entry.source.needsObservationReview ? SHA256.hash(data: record.payload) : nil
                let observations = entry.observations.enumerated().compactMap { position, observation -> PersonMemoryMatch.Observation? in
                    guard query.category == nil || query.category == observation.category else { return nil }
                    let confirmedAt = entry.content.confirmations?[position].flatMap { $0 <= now ? $0 : nil }
                    guard !query.confirmedOnly || confirmedAt != nil else { return nil }
                    let field: PersonMemoryMatch.Observation.Field?
                    if let matchesKeyword {
                        if matchesKeyword(observation.summary) { field = .summary }
                        else if matchesKeyword(observation.quotation) { field = .quotation }
                        else { return nil }
                    } else {
                        field = nil
                    }
                    let review = revision.map { revision in
                        PersonMemoryObservationReview(personRevision: person.revision, consent: consent, recordID: record.id,
                                                      recordRevision: revision, position: position, reviewedAt: now)
                    }
                    return .init(observation: observation, field: field, confirmedAt: confirmedAt, review: review)
                }
                if !observations.isEmpty {
                    entries.append(.init(id: entry.id, source: entry.source, recordedAt: entry.recordedAt, observations: observations))
                }
                if (index + 1 == scanLimit || entries.count == pageSize), index + 1 < records.count {
                    let next = PersonMemoryPage.Cursor(scope: person.scope, personRevision: person.revision,
                                                       consentRevision: consent.revision, query: query,
                                                       id: record.id, recordedAt: record.createdAt)
                    return .init(entries: entries, next: next)
                }
            }
            return .init(entries: entries, next: nil)
        }
    }

    private func activePersonRecords(for scope: PreferenceScope, at now: Date, limit: Int,
                                     after cursor: PersonMemoryPage.Cursor? = nil) throws -> [PreferenceRecord] {
        let cursorClause = cursor == nil ? "" : "AND (created_at, id) < (?, ?)"
        let cursorBindings: [PreferenceDatabase.Value] = cursor.map { [.date($0.recordedAt), .uuid($0.id)] } ?? []
        return try database.query(
            """
            SELECT id, created_at, expires_at, payload FROM person_memory
            WHERE owner = ? AND conversation = ? AND created_at <= ? AND expires_at > ?
            \(cursorClause)
            ORDER BY created_at DESC, id DESC LIMIT \(limit)
            """, scope.bindings + [.date(now), .date(now)] + cursorBindings
        ) { try PreferenceRecord(row: $0, firstColumn: 0) }
    }

    func withPersonMemoryExport<T>(for person: LocalPerson, consent: PreferenceConsent, clock: () -> Date,
                                    publish: (Data) throws -> T) throws -> T {
        guard person.scope == consent.scope else { throw StoreError.inactiveConsent }
        return try database.transaction {
            let now = clock()
            try requirePerson(person)
            try requireActive(consent, at: now)
            let recordLimit = 100
            let records = try activePersonRecords(for: person.scope, at: now, limit: recordLimit + 1)
            guard records.count <= recordLimit else { throw StoreError.exportTooLarge }
            let entries = try records.map { record in
                let memory = try openPersonMemory(record, consent: consent)
                let observations = try memory.observations.enumerated().map { index, observation in
                    let confirmedAt = memory.content.confirmations?[index]
                    guard confirmedAt.map({ $0 <= now }) != false else { throw StoreError.inactiveConsent }
                    return PersonMemoryExport.Record.Observation(category: observation.category, summary: observation.summary,
                                                                 quotation: observation.quotation, confirmedAt: confirmedAt)
                }
                return PersonMemoryExport.Record(id: memory.id, source: memory.source, recordedAt: memory.recordedAt,
                                                 expiresAt: record.expiresAt, observations: observations)
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            encoder.outputFormatting = .sortedKeys
            let data = try encoder.encode(PersonMemoryExport(personID: person.id, records: entries))
            guard data.count <= 512 * 1024 else { throw StoreError.exportTooLarge }

            let publishedAt = clock()
            guard publishedAt >= now, records.allSatisfy({ publishedAt < $0.expiresAt }) else {
                throw StoreError.inactiveConsent
            }
            try requireActive(consent, at: publishedAt)
            return try publish(data)
        }
    }

    func forgetPersonMemory(_ id: UUID, for person: LocalPerson, at now: Date) throws {
        try database.transaction {
            try requirePerson(person)
            guard try activeConsent(for: person.scope, at: now) != nil else { throw StoreError.inactiveConsent }
            try database.execute("DELETE FROM person_memory WHERE owner = ? AND conversation = ? AND id = ?",
                                 person.scope.bindings + [.uuid(id)])
        }
    }

    func setPersonObservationConfirmation(_ confirmed: Bool, reviewing review: PersonMemoryObservationReview,
                                          for person: LocalPerson, at now: Date) throws {
        try database.transaction {
            let (record, memory) = try reviewedPersonMemory(review, for: person, at: now)
            var content = memory.content
            var confirmations = content.confirmations ?? [:]
            let previous = confirmations[review.position]
            guard previous.map({ $0 <= now }) ?? true else { throw StoreError.stalePersonMemory }
            if confirmed {
                guard previous == nil else { return }
                confirmations[review.position] = now
            } else {
                guard confirmations.removeValue(forKey: review.position) != nil else { return }
            }
            content.confirmations = confirmations.isEmpty ? nil : confirmations
            try updatePersonMemory(content, record: record, consent: review.consent)
        }
    }

    func setPersonObservationCategory(_ category: MemoryObservation.Category, reviewing review: PersonMemoryObservationReview,
                                      for person: LocalPerson, at now: Date) throws {
        guard category != .copiedReply else { throw StoreError.invalidInput }
        try database.transaction {
            let (record, memory) = try reviewedPersonMemory(review, for: person, at: now)
            var content = memory.content
            let position = review.position
            guard content.confirmations?[position].map({ $0 <= now }) ?? true else { throw StoreError.stalePersonMemory }
            var overrides = content.categoryOverrides ?? [:]
            let original = content.observations[position].category
            guard category != (overrides[position] ?? original) else { return }
            overrides[position] = category == original ? nil : category
            content.categoryOverrides = overrides.isEmpty ? nil : overrides
            try updatePersonMemory(content, record: record, consent: review.consent)
        }
    }

    private func updatePersonMemory(_ content: PersonMemory.Content, record: PreferenceRecord, consent: PreferenceConsent) throws {
        let payload = try seal(JSONEncoder().encode(content),
                               using: recordBinding(record, for: consent, domain: "person-memory-v1"))
        try database.execute("UPDATE person_memory SET payload = ? WHERE owner = ? AND conversation = ? AND id = ?",
                             [.blob(payload)] + consent.scope.bindings + [.uuid(record.id)])
    }

    func confirmedPersonObservation(reviewing review: PersonMemoryObservationReview, for person: LocalPerson,
                                    at now: Date) throws -> ConfirmedPersonObservation {
        try database.transaction {
            let (record, memory) = try reviewedPersonMemory(review, for: person, at: now)
            guard let confirmedAt = memory.content.confirmations?[review.position], confirmedAt <= review.reviewedAt else {
                throw StoreError.stalePersonMemory
            }
            return .init(observation: memory.observations[review.position], source: memory.source,
                         recordedAt: record.createdAt, confirmedAt: confirmedAt,
                         expiresAt: min(record.expiresAt, review.consent.expiresAt))
        }
    }

    private func reviewedPersonMemory(_ review: PersonMemoryObservationReview, for person: LocalPerson,
                                      at now: Date) throws -> (PreferenceRecord, PersonMemory) {
        try requirePerson(person)
        guard review.consent.scope == person.scope, review.personRevision == person.revision else {
            throw StoreError.inactiveConsent
        }
        try requireActive(review.consent, at: now)
        guard review.reviewedAt <= now, let record = try personMemoryRecord(review.recordID, in: person.scope),
              record.createdAt <= now, now < record.expiresAt,
              SHA256.hash(data: record.payload) == review.recordRevision else { throw StoreError.stalePersonMemory }
        let memory = try openPersonMemory(record, consent: review.consent)
        guard memory.source.needsObservationReview, memory.content.observations.indices.contains(review.position) else {
            throw StoreError.stalePersonMemory
        }
        return (record, memory)
    }

    private func savePersonMemory(_ id: UUID, _ content: PersonMemory.Content, for person: LocalPerson,
                                  consent: PreferenceConsent, at now: Date) throws {
        try database.transaction {
            try requirePerson(person)
            guard consent.scope == person.scope, consent.revision == person.consentRevision else {
                throw StoreError.inactiveConsent
            }
            try requireActive(consent, at: now)
            try writePersonMemory(id, content, for: person, consent: consent, recordedAt: now)
        }
    }

    private func writePersonMemory(_ id: UUID, _ content: PersonMemory.Content, for person: LocalPerson,
                                   consent: PreferenceConsent, recordedAt: Date) throws {
        let bindings = person.scope.bindings + [.uuid(id)]
        if let existing = try personMemoryRecord(id, in: person.scope) {
            let saved = try openPersonMemory(existing, consent: consent)
            guard saved.source == content.source, saved.content.observations == content.observations else {
                throw StoreError.invalidInput
            }
            return
        }
        let record = PreferenceRecord(id: id, createdAt: recordedAt, expiresAt: consent.expiresAt, payload: Data())
        let payload = try seal(JSONEncoder().encode(content),
                               using: recordBinding(record, for: consent, domain: "person-memory-v1"))
        try database.execute("INSERT INTO person_memory VALUES (?, ?, ?, ?, ?, ?)",
                             bindings + [.date(recordedAt), .date(consent.expiresAt), .blob(payload)])
    }

    private func personMemoryRecord(_ id: UUID, in scope: PreferenceScope) throws -> PreferenceRecord? {
        try database.query(
            "SELECT id, created_at, expires_at, payload FROM person_memory WHERE owner = ? AND conversation = ? AND id = ?",
            scope.bindings + [.uuid(id)], row: { try PreferenceRecord(row: $0, firstColumn: 0) }
        ).first
    }

    private func openPersonMemory(_ record: PreferenceRecord, consent: PreferenceConsent) throws -> PersonMemory {
        let data = try open(record.payload, using: recordBinding(record, for: consent, domain: "person-memory-v1"))
        let content = try JSONDecoder().decode(PersonMemory.Content.self, from: data)
        if let confirmations = content.confirmations {
            guard content.source.needsObservationReview, confirmations.allSatisfy({ position, date in
                content.observations.indices.contains(position) && record.createdAt <= date && date < record.expiresAt
            }) else { throw StoreError.unreadable }
        }
        if let overrides = content.categoryOverrides {
            guard content.source.needsObservationReview, overrides.allSatisfy({ position, category in
                content.observations.indices.contains(position) && category != .copiedReply
                    && category != content.observations[position].category
            }) else { throw StoreError.unreadable }
        }
        return PersonMemory(id: record.id, recordedAt: record.createdAt, content: content)
    }

    private static func validMemoryText(_ text: String, limit: Int) -> Bool {
        text.utf8.count <= limit && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && text.unicodeScalars.allSatisfy { $0.properties.generalCategory != .control || [9, 10, 13].contains($0.value) }
    }

    private func person(_ scope: PreferenceScope, _ revision: UUID, _ profile: PersonProfile) -> LocalPerson {
        LocalPerson(scope: scope, revision: revision, consentRevision: profile.consentRevision, name: profile.name,
                    organizesMemory: profile.organizesMemory, savesCopies: profile.savesCopies)
    }

    private func requirePerson(_ current: LocalPerson) throws {
        let stored = try database.query("SELECT revision, payload FROM local_person WHERE owner = ? AND conversation = ?",
                                        current.scope.bindings) {
            try openPerson(current.scope, revision: $0.uuid(at: 0), payload: $0.blob(at: 1))
        }.first
        guard stored == current else { throw StoreError.inactiveConsent }
    }

    private func protect(_ profile: PersonProfile, _ scope: PreferenceScope, _ revision: UUID) throws -> Data {
        try seal(JSONEncoder().encode(profile), using: personBinding(scope, revision))
    }

    private func openPerson(_ scope: PreferenceScope, revision: UUID, payload: Data) throws -> LocalPerson {
        let data = try open(payload, using: personBinding(scope, revision))
        return person(scope, revision, try JSONDecoder().decode(PersonProfile.self, from: data))
    }

    private func personBinding(_ scope: PreferenceScope, _ revision: UUID) -> Data {
        Data("local-person-v1\n\(scope.ownerID)\n\(scope.conversationID)\n\(revision)".utf8)
    }

    func addEvidence(_ note: String, for consent: PreferenceConsent, until expiresAt: Date, at now: Date) throws -> UUID {
        try database.transaction {
            try requireActive(consent, at: now)
            return try insertEvidence(note, for: consent, until: expiresAt, at: now)
        }
    }

    func correctEvidence(_ id: UUID, note: String, for consent: PreferenceConsent, at now: Date) throws -> UUID {
        try database.transaction {
            try requireActive(consent, at: now)
            return try replaceEvidence(id, note: note, for: consent, at: now)
        }
    }

    func replaceEvidenceForPreference(
        _ review: PreferenceEvidenceReview, value: String, note: String, for consent: PreferenceConsent, at now: Date
    ) throws -> UUID {
        try database.transaction {
            try requireActive(consent, matching: review, at: now)
            let (preference, evidenceID) = try readablePreference(review.preferenceID, for: consent, at: now)
            try requireUnchangedDependents(review, for: consent, at: now)
            let replacement = try replaceEvidence(evidenceID, note: note, for: consent, at: now)
            return try insertPreference(value, evidenceID: replacement, for: consent, until: preference.expiresAt, at: now)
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
        try readPreferences(for: consent, at: now) { $0 }
    }

    func withPreferenceExport<T>(for consent: PreferenceConsent, clock: () -> Date, publish: (Data) throws -> T) throws -> T {
        try database.transaction {
            let now = clock()
            let snapshot = try collectPreferences(for: consent, at: now) { $0 }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            encoder.outputFormatting = .sortedKeys
            let data = try encoder.encode(PreferenceExport(conversationID: consent.scope.conversationID, preferences: snapshot))
            let publishedAt = clock()
            guard publishedAt >= now, consent.isCurrent(at: publishedAt),
                  snapshot.allSatisfy({ publishedAt < $0.expiresAt })
            else { throw StoreError.inactiveConsent }
            return try publish(data)
        }
    }

    private func readPreferences<T>(
        for consent: PreferenceConsent, at now: Date, newestFirst: Bool = false,
        limit: Int? = nil, transform: (LocalPreference) -> T?
    ) throws -> [T] {
        try database.transaction {
            try collectPreferences(for: consent, at: now, newestFirst: newestFirst, limit: limit, transform: transform)
        }
    }

    private func collectPreferences<T>(
        for consent: PreferenceConsent, at now: Date, newestFirst: Bool = false,
        limit: Int? = nil, transform: (LocalPreference) -> T?
    ) throws -> [T] {
        try requireActive(consent, at: now)
        let order = newestFirst ? "p.created_at DESC, p.id DESC" : "p.created_at, p.id"
        return try database.collect(
            """
            SELECT p.id, p.created_at, p.expires_at, p.payload, e.id, e.created_at, e.expires_at, e.payload
            FROM preference p JOIN evidence e
            ON e.owner = p.owner AND e.conversation = p.conversation AND e.id = p.evidence_id
            WHERE p.owner = ? AND p.conversation = ?
              AND p.created_at <= ? AND p.expires_at > ? AND e.created_at <= ? AND e.expires_at > ?
            ORDER BY \(order)
            """,
            consent.scope.bindings + [.date(now), .date(now), .date(now), .date(now)],
            limit: limit
        ) { row in
            let preference = try PreferenceRecord(row: row, firstColumn: 0)
            let evidence = try PreferenceRecord(row: row, firstColumn: 4)
            return transform(try decodedPreference(preference, evidence: evidence, for: consent))
        }
    }

    func retrievePreferences(
        matching text: String, for consent: PreferenceConsent, at now: Date, limit: Int = 20
    ) throws -> [LocalPreferenceMatch] {
        let matches = try keywordMatcher(text, limit: limit)
        return try readPreferences(for: consent, at: now, newestFirst: true, limit: limit) { preference in
            let field: LocalPreferenceMatch.Field
            if matches(preference.value) {
                field = .preference
            } else if matches(preference.evidenceNote) {
                field = .evidence
            } else {
                return nil
            }
            return LocalPreferenceMatch(scope: consent.scope, preference: preference, field: field)
        }
    }

    func recordPreferenceConflict(
        _ first: LocalPreference, _ second: LocalPreference, for consent: PreferenceConsent, at now: Date
    ) throws {
        guard first.id != second.id else { throw StoreError.invalidInput }
        let pair = first.id.uuidString < second.id.uuidString ? (first, second) : (second, first)
        try database.transaction {
            try requireActive(consent, at: now)
            let currentFirst = try resolvedPreference(pair.0.id, for: consent, at: now)
            let currentSecond = try resolvedPreference(pair.1.id, for: consent, at: now)
            guard currentFirst.revision == pair.0.revision, currentSecond.revision == pair.1.revision else {
                throw StoreError.stalePreference
            }
            let binding = conflictBinding(currentFirst, currentSecond, for: consent, recordedAt: now)
            let payload = try seal(Data(), using: binding)
            try database.execute(
                """
                INSERT INTO preference_conflict VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT (owner, conversation, first_id, second_id)
                DO UPDATE SET recorded_at = excluded.recorded_at, payload = excluded.payload
                """,
                consent.scope.bindings + [.uuid(pair.0.id), .uuid(pair.1.id), .date(now), .blob(payload)]
            )
        }
    }

    func preferenceConflicts(for consent: PreferenceConsent, at now: Date, limit: Int = 20) throws -> [LocalPreferenceConflict] {
        try preferenceConflictPage(for: consent, at: now, limit: limit).conflicts
    }

    func preferenceConflictPage(
        for consent: PreferenceConsent, at now: Date, after cursor: LocalPreferenceConflict? = nil, limit: Int = 20
    ) throws -> LocalPreferenceConflictPage {
        guard (1...100).contains(limit) else { throw StoreError.invalidInput }
        return try database.transaction {
            try requireActive(consent, at: now)
            let cursorFilter: String
            var values = consent.scope.bindings + [.date(now)]
            if let cursor {
                try requireCurrentConflict(cursor, for: consent, at: now)
                cursorFilter = "AND (recorded_at < ? OR (recorded_at = ? AND (first_id, second_id) > (?, ?)))"
                values += [.date(cursor.recordedAt), .date(cursor.recordedAt), .uuid(cursor.id.first), .uuid(cursor.id.second)]
            } else {
                cursorFilter = ""
            }
            let rows = try database.collect(
                """
                SELECT first_id, second_id, recorded_at, payload FROM preference_conflict
                WHERE owner = ? AND conversation = ? AND recorded_at <= ?
                \(cursorFilter)
                ORDER BY recorded_at DESC, first_id, second_id
                """,
                values,
                limit: limit + 1
            ) { row in
                try decodeConflict(row, for: consent, at: now)
            }
            let page = Array(rows.prefix(limit))
            return LocalPreferenceConflictPage(conflicts: page, next: rows.count > limit ? page.last : nil)
        }
    }

    func removePreferenceConflict(_ conflict: LocalPreferenceConflict, for consent: PreferenceConsent, at now: Date) throws {
        try database.transaction {
            try requireActive(consent, at: now)
            try requireCurrentConflict(conflict, for: consent, at: now)
            try database.execute(
                "DELETE FROM preference_conflict WHERE owner = ? AND conversation = ? AND first_id = ? AND second_id = ?",
                consent.scope.bindings + [.uuid(conflict.id.first), .uuid(conflict.id.second)]
            )
        }
    }

    private func requireCurrentConflict(_ conflict: LocalPreferenceConflict, for consent: PreferenceConsent, at now: Date) throws {
        guard conflict.consent == consent else { throw StoreError.inactiveConsent }
        guard conflict.recordedAt <= now, now < conflict.expiresAt else { throw StoreError.staleConflict }
        let current = try database.collect(
            """
            SELECT first_id, second_id, recorded_at, payload FROM preference_conflict
            WHERE owner = ? AND conversation = ? AND first_id = ? AND second_id = ? AND recorded_at = ?
            """,
            consent.scope.bindings + [.uuid(conflict.id.first), .uuid(conflict.id.second), .date(conflict.recordedAt)],
            limit: 1
        ) { row in
            try decodeConflict(row, for: consent, at: now)
        }.first
        guard current?.revision == conflict.revision else { throw StoreError.staleConflict }
    }

    private func decodeConflict(
        _ row: PreferenceDatabase.Row, for consent: PreferenceConsent, at now: Date
    ) throws -> LocalPreferenceConflict? {
        do {
            let first = try resolvedPreference(row.uuid(at: 0), for: consent, at: now)
            let second = try resolvedPreference(row.uuid(at: 1), for: consent, at: now)
            let recordedAt = try row.date(at: 2)
            let payload = try row.blob(at: 3)
            let binding = conflictBinding(first, second, for: consent, recordedAt: recordedAt)
            guard try open(payload, using: binding).isEmpty else { throw StoreError.unreadable }
            return LocalPreferenceConflict(first: first, second: second, recordedAt: recordedAt,
                                           consent: consent, revision: SHA256.hash(data: payload))
        } catch StoreError.missingPreference, StoreError.missingEvidence {
            return nil
        }
    }

    func correctPreference(_ id: UUID, value: String, for consent: PreferenceConsent, at now: Date) throws {
        try database.transaction {
            try requireActive(consent, at: now)
            let (preference, evidenceID) = try readablePreference(id, for: consent, at: now)
            _ = try readableEvidence(evidenceID, for: consent, at: now)
            let context = binding(preference, for: consent, evidenceID: evidenceID)
            let payload = try seal(textBytes(value), using: context)
            try database.execute(
                "UPDATE preference SET payload = ? WHERE owner = ? AND conversation = ? AND id = ?",
                [.blob(payload)] + consent.scope.bindings + [.uuid(id)]
            )
            try database.execute(
                "DELETE FROM preference_conflict WHERE owner = ? AND conversation = ? AND (first_id = ? OR second_id = ?)",
                consent.scope.bindings + [.uuid(id), .uuid(id)]
            )
        }
    }

    func deletePreference(_ id: UUID, for consent: PreferenceConsent) throws {
        try database.transaction {
            guard try storedConsent(for: consent.scope) == consent else { return }
            let source = try database.query(
                "SELECT evidence_id FROM preference WHERE owner = ? AND conversation = ? AND id = ?",
                consent.scope.bindings + [.uuid(id)]
            ) { try $0.uuid(at: 0) }.first
            guard let source else { return }
            try removePreference(id, evidenceID: source, in: consent.scope)
        }
    }

    func reviewPreferenceEvidence(
        _ preference: LocalPreference, for consent: PreferenceConsent, at now: Date
    ) throws -> PreferenceEvidenceReview {
        try database.transaction {
            try requireActive(consent, at: now)
            let revisions = try currentPreferenceRevisions(linkedTo: preference.evidenceID, for: consent, at: now)
            guard revisions[preference.id] == preference.revision else { throw StoreError.stalePreference }
            return PreferenceEvidenceReview(consent: consent, preferenceID: preference.id,
                                            evidenceID: preference.evidenceID, revisions: revisions)
        }
    }

    func forget(
        _ review: PreferenceEvidenceReview, removing removal: PreferenceEvidenceReview.Removal,
        for consent: PreferenceConsent, at now: Date
    ) throws {
        try database.transaction {
            try requireActive(consent, matching: review, at: now)
            switch removal {
            case .preferenceOnly:
                let (record, evidenceID) = try readablePreference(review.preferenceID, for: consent, at: now)
                guard evidenceID == review.evidenceID,
                      review.revisions[record.id] == SHA256.hash(data: record.payload) else {
                    throw StoreError.stalePreference
                }
                _ = try readableEvidence(evidenceID, for: consent, at: now)
                try removePreference(record.id, evidenceID: evidenceID, in: consent.scope)
            case .evidenceAndDependents:
                try requireUnchangedDependents(review, for: consent, at: now)
                try removeEvidence(review.evidenceID, in: consent.scope)
            }
        }
    }

    func deleteEvidence(_ id: UUID, for consent: PreferenceConsent) throws {
        try database.transaction {
            guard try storedConsent(for: consent.scope) == consent else { return }
            try removeEvidence(id, in: consent.scope)
        }
    }

    func saveCommunicationGoal(
        _ value: String, evidenceNote: String, for consent: PreferenceConsent, until expiresAt: Date, at now: Date
    ) throws -> LocalCommunicationGoal.ID {
        try database.transaction {
            try requireActive(consent, at: now)
            try checkWindow(from: now, to: expiresAt, noLaterThan: consent.expiresAt)
            let record = PreferenceRecord(id: UUID(), createdAt: now, expiresAt: expiresAt, payload: Data())
            let payload = try sealGoal(value, evidenceNote: evidenceNote, record: record, consent: consent, at: now)
            try database.execute(
                "INSERT INTO communication_goal VALUES (?, ?, ?, ?, ?, ?)",
                consent.scope.bindings + [.uuid(record.id), .date(now), .date(expiresAt), .blob(payload)]
            )
            return LocalCommunicationGoal.ID(rawValue: record.id)
        }
    }

    func communicationGoals(for consent: PreferenceConsent, at now: Date) throws -> [LocalCommunicationGoal] {
        try database.transaction {
            try collectCommunicationGoals(for: consent, at: now) { $0 }
        }
    }

    func recentCommunicationGoals(for consent: PreferenceConsent, at now: Date) throws -> [LocalCommunicationGoal] {
        try database.transaction {
            try collectCommunicationGoals(for: consent, at: now, newestFirst: true,
                                          limit: Self.recentCommunicationGoalLimit) { $0 }
        }
    }

    func communicationGoal(
        _ id: LocalCommunicationGoal.ID, expectedEvidenceID: UUID, for consent: PreferenceConsent, at now: Date
    ) throws -> LocalCommunicationGoal {
        try database.transaction {
            let (record, payload) = try confirmedGoal(id, expectedEvidenceID: expectedEvidenceID, for: consent, at: now)
            return decodedGoal(record, payload: payload, scope: consent.scope)
        }
    }

    func retrieveCommunicationGoals(
        matching text: String, for consent: PreferenceConsent, at now: Date, limit: Int = 20
    ) throws -> [LocalCommunicationGoalMatch] {
        let matches = try keywordMatcher(text, limit: limit)
        return try database.transaction {
            try collectCommunicationGoals(for: consent, at: now, newestFirst: true, limit: limit) { goal in
                if matches(goal.value) { return LocalCommunicationGoalMatch(goal: goal, field: .goal) }
                if matches(goal.evidenceNote) { return LocalCommunicationGoalMatch(goal: goal, field: .evidence) }
                return nil
            }
        }
    }

    func withCommunicationGoalExport<T>(for consent: PreferenceConsent, clock: () -> Date, publish: (Data) throws -> T) throws -> T {
        try database.transaction {
            let now = clock()
            let snapshot = try collectCommunicationGoals(for: consent, at: now) { $0 }
            let export = CommunicationGoalExport(conversationID: consent.scope.conversationID,
                                                 goals: snapshot.map(CommunicationGoalExport.Entry.init))
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            encoder.outputFormatting = .sortedKeys
            let data = try encoder.encode(export)
            let publishedAt = clock()
            guard publishedAt >= now, snapshot.allSatisfy({ publishedAt < $0.expiresAt }) else {
                throw StoreError.inactiveConsent
            }
            try requireActive(consent, at: publishedAt)
            return try publish(data)
        }
    }

    private func collectCommunicationGoals<T>(
        for consent: PreferenceConsent, at now: Date, newestFirst: Bool = false,
        limit: Int? = nil, transform: (LocalCommunicationGoal) -> T?
    ) throws -> [T] {
        try requireActive(consent, at: now)
        let order = newestFirst ? "created_at DESC, id DESC" : "created_at, id"
        return try database.collect(
            """
            SELECT id, created_at, expires_at, payload FROM communication_goal
            WHERE owner = ? AND conversation = ? AND created_at <= ? AND expires_at > ?
            ORDER BY \(order)
            """,
            consent.scope.bindings + [.date(now), .date(now)], limit: limit
        ) { row in
            let record = try PreferenceRecord(row: row, firstColumn: 0)
            let payload = try openGoal(record, consent: consent)
            guard payload.evidenceRecordedAt <= now else { return nil }
            return transform(decodedGoal(record, payload: payload, scope: consent.scope))
        }
    }

    private func decodedGoal(
        _ record: PreferenceRecord, payload: GoalPayload, scope: PreferenceScope
    ) -> LocalCommunicationGoal {
        LocalCommunicationGoal(
            id: .init(rawValue: record.id), scope: scope, value: payload.value, source: payload.source,
            evidenceID: payload.evidenceID, evidenceNote: payload.evidenceNote,
            evidenceRecordedAt: payload.evidenceRecordedAt, expiresAt: record.expiresAt
        )
    }

    func correctCommunicationGoal(
        _ id: LocalCommunicationGoal.ID, expectedEvidenceID: UUID, value: String, evidenceNote: String,
        for consent: PreferenceConsent, at now: Date
    ) throws {
        try database.transaction {
            let (record, _) = try confirmedGoal(id, expectedEvidenceID: expectedEvidenceID, for: consent, at: now)
            let payload = try sealGoal(value, evidenceNote: evidenceNote, record: record, consent: consent, at: now)
            try database.execute(
                "UPDATE communication_goal SET payload = ? WHERE owner = ? AND conversation = ? AND id = ?",
                [.blob(payload)] + consent.scope.bindings + [.uuid(id.rawValue)]
            )
        }
    }

    func deleteCommunicationGoal(
        _ id: LocalCommunicationGoal.ID, expectedEvidenceID: UUID, for consent: PreferenceConsent, at now: Date
    ) throws {
        try database.transaction {
            _ = try confirmedGoal(id, expectedEvidenceID: expectedEvidenceID, for: consent, at: now)
            try database.execute(
                "DELETE FROM communication_goal WHERE owner = ? AND conversation = ? AND id = ?",
                consent.scope.bindings + [.uuid(id.rawValue)]
            )
        }
    }

    private func confirmedGoal(
        _ id: LocalCommunicationGoal.ID, expectedEvidenceID: UUID, for consent: PreferenceConsent, at now: Date
    ) throws -> (PreferenceRecord, GoalPayload) {
        try requireActive(consent, at: now)
        let record = try database.query(
            "SELECT id, created_at, expires_at, payload FROM communication_goal WHERE owner = ? AND conversation = ? AND id = ?",
            consent.scope.bindings + [.uuid(id.rawValue)]
        ) { try PreferenceRecord(row: $0, firstColumn: 0) }.first
        guard let record, record.isCurrent(at: now) else { throw StoreError.missingGoal }
        let payload = try openGoal(record, consent: consent)
        guard payload.evidenceRecordedAt <= now else { throw StoreError.missingGoal }
        guard payload.evidenceID == expectedEvidenceID else { throw StoreError.staleGoal }
        return (record, payload)
    }

    func purgeExpired(at now: Date) throws {
        guard now.timeIntervalSinceReferenceDate.isFinite else { throw StoreError.invalidInput }
        try database.transaction {
            try database.execute("DELETE FROM memory_consent WHERE expires_at <= ?", [.date(now)])
            try database.execute("DELETE FROM evidence WHERE expires_at <= ?", [.date(now)])
            try database.execute("DELETE FROM preference WHERE expires_at <= ?", [.date(now)])
            try database.execute("DELETE FROM communication_goal WHERE expires_at <= ?", [.date(now)])
            try database.execute("DELETE FROM screenshot_import_receipt WHERE expires_at <= ?", [.date(now)])
        }
    }

    private func removePreference(_ id: UUID, evidenceID: UUID, in scope: PreferenceScope) throws {
        try database.execute(
            "DELETE FROM preference WHERE owner = ? AND conversation = ? AND id = ?",
            scope.bindings + [.uuid(id)]
        )
        try database.execute(
            """
            DELETE FROM evidence WHERE owner = ? AND conversation = ? AND id = ?
              AND NOT EXISTS (SELECT 1 FROM preference p WHERE p.owner = evidence.owner
                AND p.conversation = evidence.conversation AND p.evidence_id = evidence.id)
            """,
            scope.bindings + [.uuid(evidenceID)]
        )
    }

    private func currentPreferenceRevisions(
        linkedTo evidenceID: UUID, for consent: PreferenceConsent, at now: Date
    ) throws -> [UUID: SHA256.Digest] {
        _ = try readableEvidence(evidenceID, for: consent, at: now)
        let references = try database.query(
            """
            SELECT id, created_at, expires_at, payload FROM preference
            WHERE owner = ? AND conversation = ? AND evidence_id = ? AND expires_at > ?
            """,
            consent.scope.bindings + [.uuid(evidenceID), .date(now)]
        ) { row in
            let record = try PreferenceRecord(row: row, firstColumn: 0)
            _ = try openText(record.payload, using: binding(record, for: consent, evidenceID: evidenceID))
            guard record.createdAt <= now else { throw StoreError.stalePreference }
            return (record.id, SHA256.hash(data: record.payload))
        }
        var revisions: [UUID: SHA256.Digest] = [:]
        for (id, revision) in references {
            guard revisions.updateValue(revision, forKey: id) == nil else { throw StoreError.unreadable }
        }
        return revisions
    }

    private func requireUnchangedDependents(
        _ review: PreferenceEvidenceReview, for consent: PreferenceConsent, at now: Date
    ) throws {
        let revisions = try currentPreferenceRevisions(linkedTo: review.evidenceID, for: consent, at: now)
        guard revisions == review.revisions else { throw StoreError.stalePreference }
    }

    private func removeEvidence(_ id: UUID, in scope: PreferenceScope) throws {
        try database.execute(
            "DELETE FROM evidence WHERE owner = ? AND conversation = ? AND id = ?",
            scope.bindings + [.uuid(id)]
        )
    }

    private func replaceEvidence(_ id: UUID, note: String, for consent: PreferenceConsent, at now: Date) throws -> UUID {
        let previous = try readableEvidence(id, for: consent, at: now)
        let replacement = try insertEvidence(note, for: consent, until: previous.expiresAt, at: now)
        try removeEvidence(id, in: consent.scope)
        return replacement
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

    private func readablePreference(
        _ id: UUID, for consent: PreferenceConsent, at now: Date
    ) throws -> (PreferenceRecord, UUID) {
        let records = try database.query(
            """
            SELECT id, created_at, expires_at, payload, evidence_id
            FROM preference WHERE owner = ? AND conversation = ? AND id = ?
            """,
            consent.scope.bindings + [.uuid(id)]
        ) { row in
            (try PreferenceRecord(row: row, firstColumn: 0), try row.uuid(at: 4))
        }
        guard let (record, evidenceID) = records.first, record.isCurrent(at: now) else {
            throw StoreError.missingPreference
        }
        _ = try openText(record.payload, using: binding(record, for: consent, evidenceID: evidenceID))
        return (record, evidenceID)
    }

    private func resolvedPreference(
        _ id: UUID, for consent: PreferenceConsent, at now: Date
    ) throws -> LocalPreference {
        let (preference, evidenceID) = try readablePreference(id, for: consent, at: now)
        return try decodedPreference(preference, evidence: readableEvidence(evidenceID, for: consent, at: now), for: consent)
    }

    private func decodedPreference(
        _ preference: PreferenceRecord, evidence: PreferenceRecord, for consent: PreferenceConsent
    ) throws -> LocalPreference {
        LocalPreference(
            id: preference.id,
            value: try openText(preference.payload, using: binding(preference, for: consent, evidenceID: evidence.id)),
            evidenceID: evidence.id,
            evidenceNote: try openText(evidence.payload, using: binding(evidence, for: consent)),
            evidenceRecordedAt: evidence.createdAt,
            expiresAt: preference.expiresAt,
            revision: SHA256.hash(data: preference.payload)
        )
    }

    private func conflictBinding(
        _ first: LocalPreference, _ second: LocalPreference, for consent: PreferenceConsent, recordedAt: Date
    ) -> Data {
        Data([
            "preference-conflict-v1", consent.scope.ownerID.uuidString, consent.scope.conversationID.uuidString,
            consent.revision.uuidString, first.id.uuidString, second.id.uuidString, recordedAt.authenticationValue,
            Data(first.revision).base64EncodedString(), Data(second.revision).base64EncodedString()
        ].joined(separator: "\n").utf8)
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

    private func requireActive(_ consent: PreferenceConsent, matching review: PreferenceEvidenceReview, at now: Date) throws {
        guard review.consent == consent else { throw StoreError.inactiveConsent }
        try requireActive(consent, at: now)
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

    private func keywordMatcher(_ text: String, limit: Int) throws -> (String) -> Bool {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...100).contains(limit) else { throw StoreError.invalidInput }
        _ = try textBytes(query)
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        let locale = Locale(identifier: "en_US_POSIX")
        return { $0.range(of: query, options: options, locale: locale) != nil }
    }

    private func consentProof(_ consent: PreferenceConsent) -> Data {
        Data([
            "consent-v1", consent.scope.ownerID.uuidString, consent.scope.conversationID.uuidString,
            consent.revision.uuidString, consent.grantedAt.authenticationValue, consent.expiresAt.authenticationValue
        ].joined(separator: "\n").utf8)
    }

    private func binding(_ record: PreferenceRecord, for consent: PreferenceConsent, evidenceID: UUID? = nil) -> Data {
        recordBinding(record, for: consent, domain: evidenceID == nil ? "evidence-v1" : "preference-v1", evidenceID: evidenceID)
    }

    private func recordBinding(
        _ record: PreferenceRecord, for consent: PreferenceConsent, domain: String, evidenceID: UUID? = nil
    ) -> Data {
        Data([
            domain,
            consent.scope.ownerID.uuidString, consent.scope.conversationID.uuidString, consent.revision.uuidString,
            record.id.uuidString, record.createdAt.authenticationValue, record.expiresAt.authenticationValue,
            evidenceID?.uuidString ?? ""
        ].joined(separator: "\n").utf8)
    }

    private func sealGoal(
        _ value: String, evidenceNote: String, record: PreferenceRecord, consent: PreferenceConsent, at now: Date
    ) throws -> Data {
        _ = try textBytes(value)
        _ = try textBytes(evidenceNote)
        let payload = GoalPayload(value: value, source: .userDeclared, evidenceID: UUID(), evidenceNote: evidenceNote, evidenceRecordedAt: now)
        let data = try JSONEncoder().encode(payload)
        guard data.count <= 8_192 else { throw StoreError.invalidInput }
        return try seal(data, using: recordBinding(record, for: consent, domain: "communication-goal-v1"))
    }

    private func openGoal(_ record: PreferenceRecord, consent: PreferenceConsent) throws -> GoalPayload {
        let data = try open(record.payload, using: recordBinding(record, for: consent, domain: "communication-goal-v1"))
        guard let payload = try? JSONDecoder().decode(GoalPayload.self, from: data),
              record.createdAt <= payload.evidenceRecordedAt, payload.evidenceRecordedAt < record.expiresAt
        else { throw StoreError.unreadable }
        return payload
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
        case 1, 2, 3, 4, 5:
            guard let payload = try database.query("SELECT payload FROM store_key WHERE id = 1", row: {
                try $0.blob(at: 0)
            }).first,
                  try open(payload, using: keyProof).isEmpty else { throw StoreError.unreadable }
        default:
            throw StoreError.unsupportedSchema
        }
        if version == 0 || version == 1 {
            try database.exec(Self.goalSchema)
        }
        if version == 0 || version == 1 || version == 2 {
            try database.exec(Self.conflictSchema)
        }
        if version != 4 && version != 5 {
            try database.exec(Self.personSchema)
        }
        if version != 5 {
            try database.exec(Self.screenshotImportReceiptSchema)
            try database.exec("PRAGMA user_version = 5")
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

    private static let conflictSchema = """
        CREATE TABLE preference_conflict (
            owner TEXT NOT NULL, conversation TEXT NOT NULL, first_id TEXT NOT NULL, second_id TEXT NOT NULL,
            recorded_at REAL NOT NULL, payload BLOB NOT NULL,
            CHECK (first_id < second_id), PRIMARY KEY (owner, conversation, first_id, second_id),
            FOREIGN KEY (owner, conversation, first_id) REFERENCES preference ON DELETE CASCADE,
            FOREIGN KEY (owner, conversation, second_id) REFERENCES preference ON DELETE CASCADE
        ) WITHOUT ROWID;
        CREATE INDEX preference_conflict_second ON preference_conflict (owner, conversation, second_id);
        """

    private static let goalSchema = """
        CREATE TABLE communication_goal (
            owner TEXT NOT NULL, conversation TEXT NOT NULL, id TEXT NOT NULL,
            created_at REAL NOT NULL, expires_at REAL NOT NULL CHECK (expires_at > created_at), payload BLOB NOT NULL,
            PRIMARY KEY (owner, conversation, id),
            FOREIGN KEY (owner, conversation) REFERENCES memory_consent ON DELETE CASCADE
        ) WITHOUT ROWID;
        """

    private static let personSchema = """
        CREATE TABLE local_person (
            owner TEXT NOT NULL, conversation TEXT NOT NULL, revision TEXT NOT NULL, payload BLOB NOT NULL,
            PRIMARY KEY (owner, conversation)
        ) WITHOUT ROWID;
        CREATE TABLE person_memory (
            owner TEXT NOT NULL, conversation TEXT NOT NULL, id TEXT NOT NULL,
            created_at REAL NOT NULL, expires_at REAL NOT NULL CHECK (expires_at > created_at), payload BLOB NOT NULL,
            PRIMARY KEY (owner, conversation, id),
            FOREIGN KEY (owner, conversation) REFERENCES local_person ON DELETE CASCADE,
            FOREIGN KEY (owner, conversation) REFERENCES memory_consent ON DELETE CASCADE
        ) WITHOUT ROWID;
        """

    private static let screenshotImportReceiptSchema = """
        CREATE TABLE screenshot_import_receipt (
            id BLOB PRIMARY KEY, expires_at REAL NOT NULL
        ) WITHOUT ROWID;
        CREATE INDEX screenshot_import_receipt_expiry ON screenshot_import_receipt (expires_at);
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
        try collect(sql, values, limit: nil) { try row($0) }
    }

    func collect<T>(_ sql: String, _ values: [Value], limit: Int?, row: (Row) throws -> T?) throws -> [T] {
        try statement(sql, values) { statement in
            var rows: [T] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    if let match = try row(Row(statement: statement)) {
                        rows.append(match)
                        if rows.count == limit { return rows }
                    }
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
