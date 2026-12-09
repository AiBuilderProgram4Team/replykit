import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import SpikeCore

final class LocalPreferenceStoreTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let scope = PreferenceScope(ownerID: UUID(), conversationID: UUID())
    private let key = SymmetricKey(size: .bits256)
    private var directory: URL!
    private var url: URL { directory.appendingPathComponent("memory.sqlite") }
    private var end: Date { now.addingTimeInterval(60) }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testOptInIsScopedAndRemainsExplicitAfterReopening() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let otherContact = PreferenceScope(ownerID: scope.ownerID, conversationID: UUID())
        let otherOwner = PreferenceScope(ownerID: UUID(), conversationID: scope.conversationID)
        XCTAssertNil(try store.activeConsent(for: scope, at: now))
        let consent = try store.optIn(for: scope, until: end, at: now)
        let id = try store.savePreference("Synthetic short replies", evidenceNote: "Synthetic user instruction",
                                          for: consent, until: end, at: now)

        let reopened = try LocalPreferenceStore(url: url, key: key)
        XCTAssertEqual(try reopened.activeConsent(for: scope, at: now), consent)
        XCTAssertEqual(try reopened.optIn(for: scope, until: end.addingTimeInterval(60), at: now), consent)
        XCTAssertNil(try reopened.activeConsent(for: otherContact, at: now))
        XCTAssertNil(try reopened.activeConsent(for: otherOwner, at: now))
        let listed = try reopened.preferences(for: consent, at: now)
        XCTAssertEqual(listed.map(\.id), [id])
        XCTAssertEqual(listed.map(\.value), ["Synthetic short replies"])
        XCTAssertEqual(listed.map(\.evidenceNote), ["Synthetic user instruction"])
    }

    func testEvidenceMustBelongToTheSameContactAndOwner() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let otherContact = PreferenceScope(ownerID: scope.ownerID, conversationID: UUID())
        let otherOwner = PreferenceScope(ownerID: UUID(), conversationID: scope.conversationID)
        let first = try store.optIn(for: scope, until: end, at: now)
        let second = try store.optIn(for: otherContact, until: end, at: now)
        let third = try store.optIn(for: otherOwner, until: end, at: now)
        let evidence = try store.addEvidence("Synthetic A evidence", for: first, until: end, at: now)

        let id = try store.savePreference("Synthetic A preference", evidenceID: evidence,
                                          for: first, until: end, at: now)
        for wrong in [second, third] {
            XCTAssertThrowsError(try store.savePreference("Synthetic wrong preference", evidenceID: evidence,
                                                          for: wrong, until: end, at: now))
            try store.deleteEvidence(evidence, for: wrong)
            try store.deletePreference(id, for: wrong)
            XCTAssertTrue(try store.preferences(for: wrong, at: now).isEmpty)
        }
        XCTAssertEqual(try store.preferences(for: first, at: now).map(\.id), [id])
    }

    func testDeletingEvidenceCascadesOnlyMatchingPreferencesAndCorrectionKeepsLineage() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let evidence = try store.addEvidence("Synthetic common source", for: consent, until: end, at: now)
        let first = try store.savePreference("Synthetic first", evidenceID: evidence,
                                             for: consent, until: end, at: now)
        _ = try store.savePreference("Synthetic second", evidenceID: evidence, for: consent, until: end, at: now)
        let independent = try store.savePreference("Synthetic independent", evidenceNote: "Synthetic other source",
                                                   for: consent, until: end, at: now)

        try store.correctPreference(first, value: "Synthetic corrected", for: consent, at: now)
        let updated = try XCTUnwrap(store.preferences(for: consent, at: now).first { $0.id == first })
        XCTAssertEqual(updated.value, "Synthetic corrected")
        XCTAssertEqual(updated.evidenceID, evidence)

        try store.deleteEvidence(evidence, for: consent)
        try store.deleteEvidence(evidence, for: consent)
        XCTAssertEqual(try store.preferences(for: consent, at: now).map(\.id), [independent])
        try store.deletePreference(independent, for: consent)
        XCTAssertTrue(try store.preferences(for: consent, at: now).isEmpty)
    }

    func testRevocationPurgesAndCannotAffectRenewedConsent() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let old = try store.savePreference("Synthetic old", evidenceNote: "Synthetic old source",
                                           for: consent, until: end, at: now)
        let reopened = try LocalPreferenceStore(url: url, key: key)
        try reopened.revoke(consent)
        try store.revoke(consent)
        XCTAssertNil(try store.activeConsent(for: scope, at: now))
        XCTAssertThrowsError(try store.preferences(for: consent, at: now))
        let renewed = try store.optIn(for: scope, until: end, at: now)
        XCTAssertNotEqual(renewed, consent)
        XCTAssertTrue(try store.preferences(for: renewed, at: now).isEmpty)
        let fresh = try store.savePreference("Synthetic fresh", evidenceNote: "Synthetic fresh source",
                                             for: renewed, until: end, at: now)
        try store.revoke(consent)
        try store.deletePreference(old, for: consent)
        XCTAssertThrowsError(try store.savePreference("Synthetic stale", evidenceNote: "Synthetic stale source",
                                                      for: consent, until: end, at: now))
        XCTAssertEqual(try store.preferences(for: renewed, at: now).map(\.id), [fresh])
    }

    func testExpiryHonorsConsentEvidenceAndPreferenceAndPurgeIsDurable() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let expiredAt = now.addingTimeInterval(10)
        let evidence = try store.addEvidence("Synthetic short-lived source", for: consent, until: expiredAt, at: now)
        XCTAssertThrowsError(try store.savePreference("Synthetic beyond evidence", evidenceID: evidence,
                                                      for: consent, until: end, at: now))
        _ = try store.savePreference("Synthetic short-lived value", evidenceID: evidence,
                                     for: consent, until: expiredAt, at: now)
        XCTAssertEqual(try store.preferences(for: consent, at: now).count, 1)
        XCTAssertTrue(try store.preferences(for: consent, at: expiredAt).isEmpty)
        XCTAssertNil(try store.activeConsent(for: scope, at: now.addingTimeInterval(-1)))
        XCTAssertNil(try store.activeConsent(for: scope, at: end))
        try store.purgeExpired(at: expiredAt)
        XCTAssertTrue(try store.preferences(for: consent, at: now).isEmpty)
        try store.purgeExpired(at: end)
        XCTAssertNil(try store.activeConsent(for: scope, at: now))
    }

    func testSQLiteFileKeepsSyntheticValuesEncryptedAndRejectsWrongKey() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let value = "Synthetic preference canary 🐦"
        let evidence = "Synthetic evidence canary 🐦"
        _ = try store.savePreference(value, evidenceNote: evidence, for: consent, until: end, at: now)
        let file = try Data(contentsOf: url)
        XCTAssertTrue(file.starts(with: Data("SQLite format 3".utf8)))
        XCTAssertNil(file.range(of: Data(value.utf8)))
        XCTAssertNil(file.range(of: Data(evidence.utf8)))
        XCTAssertThrowsError(try LocalPreferenceStore(url: url, key: SymmetricKey(size: .bits256)))
        XCTAssertThrowsError(try LocalPreferenceStore(url: url, key: SymmetricKey(size: .bits128)))
        let reopened = try LocalPreferenceStore(url: url, key: key)
        XCTAssertEqual(try reopened.preferences(for: consent, at: now).map(\.value), [value])
    }

    func testInvalidPairedSaveLeavesNoEvidenceAndFailsClosed() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        XCTAssertThrowsError(try store.savePreference("   ", evidenceNote: "Synthetic atomic source",
                                                      for: consent, until: end, at: now))
        XCTAssertTrue(try store.preferences(for: consent, at: now).isEmpty)
        XCTAssertEqual(try scalar("SELECT count(*) FROM evidence"), 0)
        XCTAssertThrowsError(try store.savePreference("Synthetic value",
                                                       evidenceNote: String(repeating: "字", count: 3000),
                                                       for: consent, until: end, at: now))
        XCTAssertEqual(try scalar("SELECT count(*) FROM evidence"), 0)
    }

    func testTamperedCiphertextCannotCrossRowsOrExtendExpiry() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let first = try store.optIn(for: scope, until: end, at: now)
        let other = PreferenceScope(ownerID: scope.ownerID, conversationID: UUID())
        let second = try store.optIn(for: other, until: end, at: now)
        let firstID = try store.savePreference("Synthetic first", evidenceNote: "Synthetic first source",
                                               for: first, until: end, at: now)
        let secondID = try store.savePreference("Synthetic second", evidenceNote: "Synthetic second source",
                                                for: second, until: end, at: now)
        try execute("UPDATE preference SET payload = (SELECT payload FROM preference WHERE id = '\(firstID.uuidString)') WHERE id = '\(secondID.uuidString)'")
        XCTAssertThrowsError(try store.preferences(for: second, at: now))
        try execute("UPDATE preference SET expires_at = expires_at + 1 WHERE id = '\(firstID.uuidString)'")
        XCTAssertThrowsError(try store.preferences(for: first, at: now))
    }

    func testMigrationInitializesOnceAndRejectsFutureSchema() throws {
        try execute("PRAGMA user_version = 0")
        let store = try LocalPreferenceStore(url: url, key: key)
        XCTAssertEqual(try scalar("PRAGMA user_version"), 1)
        _ = try store.optIn(for: scope, until: end, at: now)
        _ = try LocalPreferenceStore(url: url, key: key)
        XCTAssertEqual(try scalar("SELECT count(*) FROM memory_consent"), 1)
        try execute("PRAGMA user_version = 77")
        XCTAssertThrowsError(try LocalPreferenceStore(url: url, key: key))
        XCTAssertEqual(try scalar("PRAGMA user_version"), 77)
        XCTAssertEqual(try scalar("SELECT count(*) FROM memory_consent"), 1)
    }

    func testUnversionedDatabaseWithExistingDataIsNotOverwritten() throws {
        try execute("CREATE TABLE other (value INTEGER NOT NULL); INSERT INTO other VALUES (1)")
        XCTAssertThrowsError(try LocalPreferenceStore(url: url, key: key))
        XCTAssertEqual(try scalar("PRAGMA user_version"), 0)
        XCTAssertEqual(try scalar("SELECT value FROM other"), 1)
    }

    private func execute(_ sql: String) throws {
        try withDatabase { db in
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
    }

    private func scalar(_ sql: String) throws -> Int {
        try withDatabase { db in
            var statement: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
            return Int(sqlite3_column_int64(statement, 0))
        }
    }

    private func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        return try body(XCTUnwrap(db))
    }
}
