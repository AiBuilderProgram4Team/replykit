import CryptoKit
import XCTest
@testable import SpikeCore

final class ScreenshotPeopleInboxTests: XCTestCase {
    func testConfirmedExcerptStaysBoundToOriginalGrantAndCannotReplayAfterForgetting() throws {
        try withStore { store, now in
            let owner = UUID()
            let person = try store.updatePerson(
                store.createPerson("Selected person", ownerID: owner), organizesMemory: true, savesCopies: false, at: now
            )
            let unrelated = try store.updatePerson(
                store.createPerson("Selected person", ownerID: owner), organizesMemory: true, savesCopies: false, at: now
            )
            let grant = try XCTUnwrap(store.screenshotMemoryGrant(for: person, label: person.name, at: now))
            let excerpt = "Original screenshot text.\nSame formatting stays."
            let update = ScreenshotPersonUpdate(id: UUID(), personID: person.id, revision: grant.revision,
                                                recordedAt: now, observations: [], confirmedExcerpt: excerpt)
            XCTAssertThrowsError(try store.importScreenshotMemory(update, for: unrelated, at: now))
            try store.importScreenshotMemory(update, for: person, at: now)
            try store.importScreenshotMemory(update, for: person, at: now)
            let entries = try store.personMemory(for: person, at: now)
            XCTAssertEqual(entries.count, 1)
            XCTAssertEqual(entries.first?.source, .confirmedScreenshot)
            XCTAssertEqual(entries.first?.observations.first?.summary, excerpt)
            XCTAssertTrue(try store.personMemory(for: unrelated, at: now).isEmpty)

            try store.forgetPersonMemory(update.id, for: person, at: now)
            try store.importScreenshotMemory(update, for: person, at: now)
            XCTAssertTrue(try store.personMemory(for: person, at: now).isEmpty)
            try store.revoke(try XCTUnwrap(store.personConsent(for: person, at: now)))
            XCTAssertThrowsError(try store.importScreenshotMemory(update, for: person, at: now))
        }
    }

    func testNewDraftAndExcerptImportTogetherWithOriginalExpiryAndCannotResurrect() throws {
        try withStore { store, now in
            let owner = UUID()
            let id = UUID()
            let revision = UUID()
            let recorded = now.addingTimeInterval(-120)
            let update = ScreenshotPersonUpdate(id: UUID(), personID: id, revision: revision, recordedAt: recorded,
                                                observations: [], confirmedExcerpt: "Can we meet at three?",
                                                newPersonName: "Synthetic person")
            let expired = ScreenshotPersonUpdate(id: UUID(), personID: id, revision: revision,
                                                 recordedAt: now.addingTimeInterval(-86_400), observations: [],
                                                 confirmedExcerpt: "Old text", newPersonName: "Synthetic person")
            let invalid = ScreenshotPersonUpdate(id: UUID(), personID: id, revision: revision, recordedAt: recorded,
                                                 observations: [], confirmedExcerpt: "   ", newPersonName: "Synthetic person")
            XCTAssertThrowsError(try store.importScreenshotPerson(expired, ownerID: owner, at: now))
            XCTAssertThrowsError(try store.importScreenshotPerson(invalid, ownerID: owner, at: now))
            XCTAssertTrue(try store.people(ownerID: owner).isEmpty)

            try store.importScreenshotPerson(update, ownerID: owner, at: now)
            try store.importScreenshotPerson(update, ownerID: owner, at: now)
            let person = try XCTUnwrap(store.people(ownerID: owner).first)
            XCTAssertEqual(person.id, id)
            XCTAssertEqual(person.name, "Synthetic person")
            XCTAssertTrue(person.organizesMemory)
            XCTAssertFalse(person.savesCopies)
            XCTAssertEqual(try store.personConsent(for: person, at: now)?.expiresAt, recorded.addingTimeInterval(7 * 86_400))
            let records = try store.personMemory(for: person, at: now)
            XCTAssertEqual(records.map(\.id), [update.id])
            XCTAssertEqual(records.first?.observations.first?.summary, update.confirmedExcerpt)
            XCTAssertThrowsError(try store.importScreenshotMemory(update, for: person, at: now))

            try store.removePerson(person)
            try store.importScreenshotPerson(update, ownerID: owner, at: now)
            let altered = ScreenshotPersonUpdate(id: UUID(), personID: id, revision: revision, recordedAt: recorded,
                                                 observations: [], confirmedExcerpt: "Another message", newPersonName: "Another name")
            try store.importScreenshotPerson(altered, ownerID: owner, at: now)
            XCTAssertTrue(try store.people(ownerID: owner).isEmpty)
        }
    }

    func testDraftEnvelopeRequiresExactShapeAndProtectsNameAndFullExcerpt() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let key = Curve25519.KeyAgreement.PrivateKey()
        let grant = ScreenshotPersonGrant(id: UUID(), revision: UUID(), label: "Existing", expiresAt: now.addingTimeInterval(60))
        let excerpt = "Exact excerpt: " + String(repeating: "\"", count: 2_785)
        let update = ScreenshotPersonUpdate(id: UUID(), personID: UUID(), revision: UUID(), recordedAt: now,
                                            observations: [], confirmedExcerpt: excerpt, newPersonName: "Draft name")
        XCTAssertThrowsError(try ScreenshotPeopleEnvelope.seal(update, grant: grant, to: key.publicKey))
        let sealed = try ScreenshotPeopleEnvelope.seal(update, grant: nil, to: key.publicKey)
        let wire = String(decoding: try JSONEncoder().encode(sealed), as: UTF8.self)
        XCTAssertFalse(wire.contains("Draft name"))
        XCTAssertFalse(wire.contains("Exact excerpt"))
        XCTAssertEqual(try sealed.open(with: key, at: now), update)
        XCTAssertThrowsError(try sealed.open(with: .init(), at: now))
        XCTAssertThrowsError(try sealed.open(with: key, at: now.addingTimeInterval(86_400)))
    }

    func testInboxOnlyImportsForTheOriginalActiveGrant() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LocalPreferenceStore(
            url: directory.appending(path: "preferences.sqlite"), key: .init(size: .bits256)
        )
        let owner = UUID()
        let first = try store.updatePerson(
            store.createPerson("Synthetic First", ownerID: owner), organizesMemory: true, savesCopies: false, at: now
        )
        let second = try store.updatePerson(
            store.createPerson("Synthetic Second", ownerID: owner), organizesMemory: true, savesCopies: false, at: now
        )
        let grant = try XCTUnwrap(store.screenshotMemoryGrant(for: first, label: first.name, at: now))
        let update = ScreenshotPersonUpdate(
            id: UUID(), personID: first.id, revision: grant.revision, recordedAt: now,
            observations: [.init(category: .plan, summary: "A meeting time", quotation: "At three.")]
        )
        XCTAssertThrowsError(try store.importScreenshotMemory(update, for: second, at: now))
        try store.importScreenshotMemory(update, for: first, at: now)
        XCTAssertEqual(try store.personMemory(for: first, at: now).first?.observations, update.observations)
        try store.forgetPersonMemory(update.id, for: first, at: now)
        try store.importScreenshotMemory(update, for: first, at: now)
        XCTAssertTrue(try store.personMemory(for: first, at: now).isEmpty)
        let consent = try XCTUnwrap(store.personConsent(for: first, at: now))
        try store.revoke(consent)
        XCTAssertThrowsError(try store.importScreenshotMemory(update, for: first, at: now))
        let renewed = try store.updatePerson(first, organizesMemory: true, savesCopies: false, at: now.addingTimeInterval(1))
        XCTAssertThrowsError(try store.importScreenshotMemory(update, for: renewed, at: now.addingTimeInterval(1)))
        XCTAssertTrue(try store.personMemory(for: renewed, at: now.addingTimeInterval(1)).isEmpty)
    }

    func testSelectedGrantBindsEncryptedEvidenceToExactPersonAndExpiry() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let key = Curve25519.KeyAgreement.PrivateKey()
        let person = ScreenshotPersonGrant(
            id: UUID(), revision: UUID(), label: "Synthetic recipient", expiresAt: now.addingTimeInterval(60)
        )
        let observation = MemoryObservation(category: .plan, summary: "Meet at three.", quotation: "Meet at three")
        let update = ScreenshotPersonUpdate(
            id: UUID(), personID: person.id, revision: person.revision,
            recordedAt: now, observations: [observation]
        )
        let envelope = try ScreenshotPeopleEnvelope.seal(update, grant: person, to: key.publicKey)
        let encoded = try JSONEncoder().encode(envelope)
        let wire = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertFalse(wire.contains("Meet at three"))
        XCTAssertFalse(wire.contains(person.id.uuidString))
        XCTAssertEqual(try envelope.open(with: key, at: now), update)
        XCTAssertThrowsError(try envelope.open(with: .init(), at: now))
        XCTAssertThrowsError(try envelope.open(with: key, at: person.expiresAt))
        XCTAssertFalse(update.matches(.init(id: person.id, revision: UUID(), label: person.label, expiresAt: person.expiresAt), at: now))
        XCTAssertFalse(update.matches(.init(id: UUID(), revision: person.revision, label: person.label, expiresAt: person.expiresAt), at: now))
        XCTAssertTrue(update.matches(person, at: now))
    }

    private func withStore(_ test: (LocalPreferenceStore, Date) throws -> Void) throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LocalPreferenceStore(url: directory.appending(path: "preferences.sqlite"), key: .init(size: .bits256))
        try test(store, now)
    }
}
