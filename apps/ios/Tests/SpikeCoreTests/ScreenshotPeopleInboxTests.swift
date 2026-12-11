import CryptoKit
import XCTest
@testable import SpikeCore

final class ScreenshotPeopleInboxTests: XCTestCase {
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
}
