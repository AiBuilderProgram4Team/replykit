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

    func testPersonMemoryReviewUsesCompleteSavedExcerptsAndOnlyConfirmedQuotations() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let person = try store.updatePerson(store.createPerson("Synthetic Sam", ownerID: scope.ownerID),
                                            organizesMemory: true, savesCopies: true, at: now)
        let other = try store.updatePerson(store.createPerson(person.name, ownerID: scope.ownerID),
                                           organizesMemory: true, savesCopies: false, at: now)
        let consent = try XCTUnwrap(store.personConsent(for: person, at: now))
        let original = "Is Friday still good?\nI can after four.\nLet's meet outside the station."
        let stored = try archiveReviewExcerpt(original, for: person, in: store, at: now)
        _ = try archiveReviewExcerpt("A different person's saved conversation.", for: other, in: store, at: now)

        let later = now.addingTimeInterval(20)
        let observationRecord = UUID()
        let observations = [
            MemoryObservation(category: .plan, summary: "Unverified model paraphrase", quotation: "Let's meet at four."),
            MemoryObservation(category: .boundary, summary: "Don't call", quotation: "Please text instead."),
        ]
        try store.saveOrganizedMemory(observationRecord, source: .text, text: "Let's meet at four. Please text instead.",
                                      observations: observations, for: person, consent: consent, at: later)
        try store.saveCopiedReply(UUID(), text: "An unsent suggested reply.", for: person, at: later)
        let plan = try XCTUnwrap(PersonMemoryQuery(keyword: "", category: .plan))
        let review = try XCTUnwrap(store.searchPersonMemory(plan, for: person, at: later).entries.first?.observations.first?.review)
        try store.setPersonObservationConfirmation(true, reviewing: review, for: person, at: later)

        let retained = try store.updatePerson(person, organizesMemory: false, savesCopies: false, at: later)
        let all = try store.preparePersonMemoryReview(.all, for: retained, at: later)
        XCTAssertEqual(all.evidence.map(\.recordID), [stored, observationRecord])
        XCTAssertEqual(all.evidence.map(\.text), [original, "Let's meet at four."])
        XCTAssertEqual(all.evidence.map(\.recordedAt), [now, later])
        XCTAssertEqual(all.evidence.map(\.observationPosition), [nil, 0])
        XCTAssertEqual(all.evidence.map(\.source), [.confirmedScreenshot, .text])
        XCTAssertEqual(all.expiresAt, consent.expiresAt)
        XCTAssertEqual(try store.preparePersonMemoryReview(.category(.plan), for: retained, at: later).evidence,
                       Array(all.evidence.suffix(1)))
        XCTAssertTrue(try store.preparePersonMemoryReview(.category(.boundary), for: retained, at: later).evidence.isEmpty)
        XCTAssertTrue(try store.preparePersonMemoryReview(.category(.other), for: retained, at: later).evidence.isEmpty)
        XCTAssertEqual(try store.preparePersonMemoryReview(.record(stored), for: retained, at: later).evidence,
                       Array(all.evidence.prefix(1)))
        XCTAssertThrowsError(try store.validatePersonMemoryReview(all, for: other, at: later))

        let confirmed = try XCTUnwrap(store.searchPersonMemory(plan, for: retained, at: later).entries.first?.observations.first?.review)
        try store.setPersonObservationConfirmation(false, reviewing: confirmed, for: retained, at: later)
        XCTAssertThrowsError(try store.validatePersonMemoryReview(all, for: retained, at: later))
        XCTAssertTrue(try store.preparePersonMemoryReview(.category(.plan), for: retained, at: later).evidence.isEmpty)
    }

    func testPersonMemoryReviewRevalidatesSelectionBeforePublishing() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let person = try store.updatePerson(store.createPerson("Synthetic", ownerID: scope.ownerID),
                                            organizesMemory: true, savesCopies: false, at: now)
        let id = try archiveReviewExcerpt("First synthetic conversation.", for: person, in: store, at: now)
        let solo = try store.preparePersonMemoryReview(.record(id), for: person, at: now)
        let all = try store.preparePersonMemoryReview(.all, for: person, at: now)
        let later = now.addingTimeInterval(1)
        let secondConnection = try LocalPreferenceStore(url: url, key: key)

        XCTAssertNoThrow(try secondConnection.validatePersonMemoryReview(all, for: person, at: later))
        XCTAssertThrowsError(try store.validatePersonMemoryReview(all, for: person, at: now.addingTimeInterval(-1)))
        _ = try archiveReviewExcerpt("Second synthetic conversation.", for: person, in: secondConnection, at: later)
        XCTAssertThrowsError(try store.validatePersonMemoryReview(all, for: person, at: later))
        XCTAssertNoThrow(try store.validatePersonMemoryReview(solo, for: person, at: later))
        try secondConnection.forgetPersonMemory(id, for: person, at: later)
        XCTAssertThrowsError(try store.validatePersonMemoryReview(solo, for: person, at: later))

        let surviving = try store.preparePersonMemoryReview(.all, for: person, at: later)
        XCTAssertThrowsError(try store.validatePersonMemoryReview(surviving, for: person, at: surviving.expiresAt))
        try secondConnection.revoke(XCTUnwrap(store.personConsent(for: person, at: later)))
        XCTAssertThrowsError(try store.validatePersonMemoryReview(surviving, for: person, at: later))
    }

    private func archiveReviewExcerpt(_ text: String, for person: LocalPerson,
                                      in store: LocalPreferenceStore, at date: Date) throws -> UUID {
        let grant = try XCTUnwrap(store.screenshotMemoryGrant(for: person, label: person.name, at: date))
        let entry = ScreenshotPersonUpdate(id: UUID(), personID: grant.id, revision: grant.revision,
                                           recordedAt: date, observations: [], confirmedExcerpt: text)
        try store.importScreenshotMemory(entry, for: person, at: date)
        return entry.id
    }

    func testPersonMemoryRequiresCurrentOptInAndKeepsEvidenceWithSelectedPerson() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let first = try store.createPerson("Synthetic Sam", ownerID: scope.ownerID)
        let second = try store.createPerson("Synthetic Sam", ownerID: scope.ownerID)
        XCTAssertNotEqual(first.id, second.id)
        let manual = try store.optIn(for: first.scope, until: end, at: now)
        let source = UUID()
        let evidence = "Meet at three near the station."
        let model = [MemoryObservation(category: .plan, summary: "Meet at three", quotation: "Meet at three")]
        XCTAssertThrowsError(try store.saveOrganizedMemory(
            source, source: .imageText, text: evidence, observations: model, for: first, consent: manual, at: now
        ))
        let authorized = try store.updatePerson(first, organizesMemory: true, savesCopies: false, at: now)
        try store.saveOrganizedMemory(source, source: .imageText, text: evidence, observations: model, for: authorized, consent: manual, at: now)
        try store.saveOrganizedMemory(source, source: .imageText, text: evidence, observations: model, for: authorized, consent: manual, at: now)
        let reopened = try LocalPreferenceStore(url: url, key: key)
        let saved = try reopened.personMemory(for: authorized, at: now)
        XCTAssertEqual(saved.map(\.id), [source])
        XCTAssertEqual(saved.first?.observations, model)
        XCTAssertEqual(saved.first?.source, .imageText)
        XCTAssertTrue(try reopened.personMemory(for: second, at: now).isEmpty)
        let invented = [MemoryObservation(category: .plan, summary: "Meet at six", quotation: "Meet at six")]
        XCTAssertThrowsError(try reopened.saveOrganizedMemory(
            UUID(), source: .text, text: evidence, observations: invented, for: authorized, consent: manual, at: now
        ))
        let disabled = try reopened.updatePerson(authorized, organizesMemory: false, savesCopies: false, at: now)
        let enabled = try store.updatePerson(disabled, organizesMemory: true, savesCopies: false, at: now)
        XCTAssertThrowsError(try store.saveOrganizedMemory(
            UUID(), source: .text, text: evidence, observations: model, for: authorized, consent: manual, at: now
        ))
        try store.forgetPersonMemory(source, for: enabled, at: now)
        XCTAssertTrue(try reopened.personMemory(for: enabled, at: now).isEmpty)
    }

    func testManualReconsentCannotRestorePersonCopyOptIn() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let person = try store.createPerson("Synthetic name", ownerID: scope.ownerID)
        let allowed = try store.updatePerson(person, organizesMemory: false, savesCopies: true, at: now)
        let consent = try XCTUnwrap(store.personConsent(for: allowed, at: now))
        let id = UUID()
        try store.saveCopiedReply(id, text: "Synthetic copied draft", for: allowed, at: now)
        let saved = try store.personMemory(for: allowed, at: now)
        XCTAssertEqual(saved.first?.source, .copiedReply)
        XCTAssertEqual(saved.first?.observations.first?.category, .copiedReply)
        let bytes = try Data(contentsOf: url)
        XCTAssertNil(bytes.range(of: Data("Synthetic copied draft".utf8)))
        XCTAssertNil(bytes.range(of: Data("Synthetic name".utf8)))

        try store.revoke(consent)
        _ = try store.optIn(for: person.scope, until: end, at: now)
        XCTAssertNil(try store.personConsent(for: allowed, at: now))
        XCTAssertThrowsError(try store.saveCopiedReply(id, text: "Synthetic copied draft", for: allowed, at: now))
        XCTAssertTrue(try store.personMemory(for: allowed, at: now).isEmpty)
    }

    func testPersonMemorySearchKeepsSourceAndMatchesOnlyTheSelectedPersonAndCategory() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let screenshot = UUID()
        let personID = UUID()
        for owner in [scope.ownerID, UUID()] {
            try store.importScreenshotPerson(.init(id: screenshot, personID: personID, revision: UUID(), recordedAt: now,
                                                   observations: [],
                                                   confirmedExcerpt: owner == scope.ownerID ? "Café by the station" : "Café of another owner",
                                                   newPersonName: "Synthetic Sam"), ownerID: owner, at: now)
        }
        let selected = try XCTUnwrap(store.people(ownerID: scope.ownerID).first)
        let person = try store.updatePerson(selected, organizesMemory: true, savesCopies: true, at: now)
        let consent = try XCTUnwrap(store.personConsent(for: person, at: now))
        let other = try store.updatePerson(store.createPerson(person.name, ownerID: scope.ownerID),
                                           organizesMemory: false, savesCopies: true, at: now)
        try store.saveCopiedReply(UUID(), text: "Café of another contact", for: other, at: now)
        let copy = UUID()
        try store.saveCopiedReply(copy, text: "Let's meet at the café", for: person, at: now.addingTimeInterval(1))
        let organized = UUID()
        try store.saveOrganizedMemory(organized, source: .imageText, text: "That café works. Please text first.",
                                      observations: [
                                          .init(category: .plan, summary: "Meet by the station", quotation: "That café works."),
                                          .init(category: .preference, summary: "Text before arriving", quotation: "Please text first."),
                                      ], for: person, consent: consent, at: now.addingTimeInterval(2))

        let reopened = try LocalPreferenceStore(url: url, key: key)
        let query = try XCTUnwrap(PersonMemoryQuery(keyword: "  CAFE ", category: nil))
        let page = try reopened.searchPersonMemory(query, for: person, at: now.addingTimeInterval(3))
        XCTAssertEqual(page.entries.map(\.id), [organized, copy, screenshot])
        XCTAssertEqual(page.entries.map(\.source), [.imageText, .copiedReply, .confirmedScreenshot])
        XCTAssertEqual(page.entries.map(\.recordedAt), [now.addingTimeInterval(2), now.addingTimeInterval(1), now])
        XCTAssertEqual(page.entries.map { $0.observations.map(\.field) }, [[.quotation], [.summary], [.summary]])
        XCTAssertEqual(page.entries.last?.observations.first?.observation.summary, "Café by the station")
        XCTAssertNil(page.next)

        let copiedOnly = try XCTUnwrap(PersonMemoryQuery(keyword: "café", category: .copiedReply))
        XCTAssertEqual(try reopened.searchPersonMemory(copiedOnly, for: person, at: now.addingTimeInterval(3)).entries.map(\.id), [copy])
        let anotherCategory = try XCTUnwrap(PersonMemoryQuery(keyword: "café", category: .preference))
        XCTAssertTrue(try reopened.searchPersonMemory(anotherCategory, for: person, at: now.addingTimeInterval(3)).entries.isEmpty)
        XCTAssertNil(PersonMemoryQuery(keyword: "test\u{0}", category: nil))
        XCTAssertNil(PersonMemoryQuery(keyword: String(repeating: "測", count: 3_000), category: nil))
    }

    func testPersonObservationConfirmationIsIndividualAndPersistsWithItsEvidence() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let person = try store.updatePerson(store.createPerson("Synthetic Sam", ownerID: scope.ownerID),
                                            organizesMemory: true, savesCopies: true, at: now)
        let consent = try XCTUnwrap(store.personConsent(for: person, at: now))
        let id = UUID()
        let excerpt = "Meet by the east entrance. Please text first."
        let observations = [
            MemoryObservation(category: .plan, summary: "Meet at the entrance", quotation: "east entrance"),
            MemoryObservation(category: .boundary, summary: "Text before arriving", quotation: "Please text first."),
        ]
        try store.saveOrganizedMemory(id, source: .imageText, text: excerpt, observations: observations,
                                      for: person, consent: consent, at: now)
        try store.saveCopiedReply(UUID(), text: "A draft was copied", for: person, at: now)
        let browse = try XCTUnwrap(PersonMemoryQuery(keyword: "", category: nil))
        let approved = try XCTUnwrap(PersonMemoryQuery(keyword: "", category: nil, confirmedOnly: true))
        let page = try store.searchPersonMemory(browse, for: person, at: now)
        let pending = try XCTUnwrap(page.entries.first(where: { $0.id == id }))
        XCTAssertNil(page.entries.first(where: { $0.source == .copiedReply })?.observations.first?.review)
        XCTAssertTrue(try store.searchPersonMemory(approved, for: person, at: now).entries.isEmpty)

        let first = try XCTUnwrap(pending.observations[0].review)
        let second = try XCTUnwrap(pending.observations[1].review)
        let reviewedAt = now.addingTimeInterval(1)
        let reopened = try LocalPreferenceStore(url: url, key: key)
        try reopened.setPersonObservationConfirmation(true, reviewing: first, for: person, at: reviewedAt)
        XCTAssertThrowsError(try store.setPersonObservationConfirmation(true, reviewing: second, for: person, at: reviewedAt)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .stalePersonMemory)
        }
        let selected = try XCTUnwrap(store.searchPersonMemory(approved, for: person, at: reviewedAt).entries.first)
        XCTAssertEqual(selected.id, id)
        XCTAssertEqual(selected.source, .imageText)
        XCTAssertEqual(selected.recordedAt, now)
        XCTAssertEqual(selected.observations.map(\.observation), [observations[0]])
        XCTAssertEqual(selected.observations.first?.confirmedAt, reviewedAt)
        XCTAssertTrue(try store.searchPersonMemory(approved, for: person, at: now).entries.isEmpty)
        let earlierView = try XCTUnwrap(store.searchPersonMemory(browse, for: person, at: now).entries
            .first(where: { $0.id == id })?.observations.first)
        XCTAssertNil(earlierView.confirmedAt)
        let hiddenConfirmation = try XCTUnwrap(earlierView.review)
        XCTAssertThrowsError(try store.setPersonObservationConfirmation(false, reviewing: hiddenConfirmation, for: person, at: now))

        try store.saveOrganizedMemory(id, source: .imageText, text: excerpt, observations: observations,
                                      for: person, consent: consent, at: reviewedAt)
        let confirmed = try XCTUnwrap(selected.observations.first?.review)
        try store.setPersonObservationConfirmation(false, reviewing: confirmed, for: person, at: reviewedAt)
        XCTAssertTrue(try reopened.searchPersonMemory(approved, for: person, at: reviewedAt).entries.isEmpty)
        XCTAssertEqual(try reopened.personMemory(for: person, at: reviewedAt).first(where: { $0.id == id })?.observations, observations)
    }

    func testPersonObservationConfirmationRejectsWrongPersonLostConsentAndRecreatedEvidence() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let person = try store.updatePerson(store.createPerson("Synthetic Sam", ownerID: scope.ownerID),
                                            organizesMemory: true, savesCopies: false, at: now)
        let other = try store.createPerson(person.name, ownerID: scope.ownerID)
        let consent = try XCTUnwrap(store.personConsent(for: person, at: now))
        let id = UUID()
        let observation = MemoryObservation(category: .preference, summary: "Text first", quotation: "Text first")
        try store.saveOrganizedMemory(id, source: .text, text: "Text first", observations: [observation],
                                      for: person, consent: consent, at: now)
        let browse = try XCTUnwrap(PersonMemoryQuery(keyword: "", category: nil))
        let shown = try XCTUnwrap(store.searchPersonMemory(browse, for: person, at: now).entries.first?.observations.first?.review)

        XCTAssertThrowsError(try store.setPersonObservationConfirmation(true, reviewing: shown, for: other, at: now))
        XCTAssertThrowsError(try store.setPersonObservationConfirmation(true, reviewing: shown, for: person, at: consent.expiresAt))
        let later = try XCTUnwrap(store.searchPersonMemory(browse, for: person, at: now.addingTimeInterval(2))
            .entries.first?.observations.first?.review)
        XCTAssertThrowsError(try store.setPersonObservationConfirmation(true, reviewing: later, for: person, at: now))
        try store.forgetPersonMemory(id, for: person, at: now)
        try store.saveOrganizedMemory(id, source: .text, text: "Text first", observations: [observation],
                                      for: person, consent: consent, at: now)
        XCTAssertThrowsError(try store.setPersonObservationConfirmation(true, reviewing: shown, for: person, at: now)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .stalePersonMemory)
        }
        let current = try XCTUnwrap(store.searchPersonMemory(browse, for: person, at: now).entries.first?.observations.first?.review)
        try store.revoke(consent)
        _ = try store.optIn(for: person.scope, until: end, at: now)
        XCTAssertThrowsError(try store.setPersonObservationConfirmation(true, reviewing: current, for: person, at: now))
        XCTAssertTrue(try store.searchPersonMemory(browse, for: person, at: now).entries.isEmpty)
    }

    func testPersonObservationCategoryCorrectionKeepsEvidenceAndAuthorization() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let person = try store.updatePerson(store.createPerson("Synthetic Sam", ownerID: scope.ownerID),
                                            organizesMemory: true, savesCopies: false, at: now)
        let consent = try XCTUnwrap(store.personConsent(for: person, at: now))
        let id = UUID()
        let excerpt = "Please text first. Meet by the east entrance."
        let original = MemoryObservation(category: .plan, summary: "Text before arrival", quotation: "Please text first.")
        let sibling = MemoryObservation(category: .plan, summary: "East entrance", quotation: "Meet by the east entrance.")
        try store.saveOrganizedMemory(id, source: .imageText, text: excerpt, observations: [original, sibling],
                                      for: person, consent: consent, at: now)

        let plans = try XCTUnwrap(PersonMemoryQuery(keyword: "", category: .plan))
        let shown = try XCTUnwrap(store.searchPersonMemory(plans, for: person, at: now).entries.first?.observations)
        let approvedAt = now.addingTimeInterval(1)
        try store.setPersonObservationConfirmation(true, reviewing: try XCTUnwrap(shown.first?.review),
                                                   for: person, at: approvedAt)
        let approved = try XCTUnwrap(store.searchPersonMemory(plans, for: person, at: approvedAt)
            .entries.first?.observations.first?.review)
        let priorSnapshot = try store.preparePersonMemoryReview(.category(.plan), for: person, at: approvedAt)
        let editedAt = approvedAt.addingTimeInterval(1)
        let reopened = try LocalPreferenceStore(url: url, key: key)
        try reopened.setPersonObservationCategory(.boundary, reviewing: approved, for: person, at: editedAt)
        XCTAssertThrowsError(try store.confirmedPersonObservation(reviewing: approved, for: person, at: editedAt))
        XCTAssertThrowsError(try store.validatePersonMemoryReview(priorSnapshot, for: person, at: editedAt))
        XCTAssertEqual(try store.searchPersonMemory(plans, for: person, at: editedAt).entries.first?.observations
            .map(\.observation), [sibling])
        XCTAssertEqual(try store.preparePersonMemoryReview(.category(.plan), for: person, at: editedAt).evidence, [])

        let changed = MemoryObservation(category: .boundary, summary: original.summary, quotation: original.quotation)
        let boundaries = try XCTUnwrap(PersonMemoryQuery(keyword: "text first", category: .boundary, confirmedOnly: true))
        let result = try XCTUnwrap(store.searchPersonMemory(boundaries, for: person, at: editedAt).entries.first)
        XCTAssertEqual(result.id, id)
        XCTAssertEqual(result.source, .imageText)
        XCTAssertEqual(result.recordedAt, now)
        XCTAssertEqual(result.observations.map(\.observation), [changed])
        let currentReview = try XCTUnwrap(result.observations.first?.review)
        let reference = try reopened.confirmedPersonObservation(reviewing: currentReview, for: person, at: editedAt)
        XCTAssertEqual(reference.observation, changed)
        XCTAssertEqual(reference.confirmedAt, approvedAt)
        XCTAssertEqual(reference.expiresAt, consent.expiresAt)
        XCTAssertEqual(try reopened.preparePersonMemoryReview(.category(.boundary), for: person, at: editedAt).evidence
            .map(\.text), [original.quotation])

        try reopened.saveOrganizedMemory(id, source: .imageText, text: excerpt, observations: [original, sibling],
                                        for: person, consent: consent, at: editedAt)
        XCTAssertThrowsError(try reopened.saveOrganizedMemory(id, source: .imageText, text: excerpt,
                                                             observations: [changed, sibling], for: person, consent: consent,
                                                             at: editedAt))
        let export = try store.withPersonMemoryExport(for: person, consent: consent, clock: { editedAt }) { $0 }
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: export) as? [String: Any])
        XCTAssertEqual(document["format"] as? String, "replykit-person-memory/v1")
        let exported = try XCTUnwrap((document["records"] as? [[String: Any]])?.first?["observations"]
            as? [[String: Any]])
        XCTAssertEqual(exported.compactMap { $0["category"] as? String }, ["boundary", "plan"])
        XCTAssertEqual(exported.compactMap { $0["quotation"] as? String }, [original.quotation, sibling.quotation])
        XCTAssertEqual(exported.first?["confirmedAt"] as? Double, approvedAt.timeIntervalSince1970)
        XCTAssertNil(exported.last?["confirmedAt"])

        try reopened.setPersonObservationCategory(.boundary, reviewing: currentReview, for: person, at: editedAt)
        XCTAssertEqual(try store.confirmedPersonObservation(reviewing: currentReview, for: person, at: editedAt).observation,
                       changed)
        try reopened.setPersonObservationCategory(.plan, reviewing: currentReview, for: person, at: editedAt)
        XCTAssertEqual(try store.personMemory(for: person, at: editedAt).first?.observations, [original, sibling])
        XCTAssertThrowsError(try store.confirmedPersonObservation(reviewing: approved, for: person, at: editedAt))
    }

    func testPersonObservationCategoryCorrectionRejectsStaleAndCrossPersonChanges() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let person = try store.updatePerson(store.createPerson("Synthetic Sam", ownerID: scope.ownerID),
                                            organizesMemory: true, savesCopies: false, at: now)
        let other = try store.updatePerson(store.createPerson(person.name, ownerID: scope.ownerID),
                                           organizesMemory: true, savesCopies: false, at: now)
        let consent = try XCTUnwrap(store.personConsent(for: person, at: now))
        let original = MemoryObservation(category: .other, summary: "Text first", quotation: "Text first")
        try store.saveOrganizedMemory(UUID(), source: .text, text: "Text first", observations: [original],
                                      for: person, consent: consent, at: now)
        let all = try XCTUnwrap(PersonMemoryQuery(keyword: "", category: nil))
        let confirmed = try XCTUnwrap(PersonMemoryQuery(keyword: "", category: nil, confirmedOnly: true))
        let review = try XCTUnwrap(store.searchPersonMemory(all, for: person, at: now)
            .entries.first?.observations.first?.review)

        XCTAssertThrowsError(try store.setPersonObservationCategory(.plan, reviewing: review, for: other, at: now))
        XCTAssertThrowsError(try store.setPersonObservationCategory(.copiedReply, reviewing: review, for: person, at: now))
        XCTAssertThrowsError(try store.setPersonObservationCategory(.plan, reviewing: review, for: person, at: consent.expiresAt))
        try store.setPersonObservationCategory(.preference, reviewing: review, for: person, at: now)
        XCTAssertThrowsError(try store.setPersonObservationCategory(.plan, reviewing: review, for: person, at: now))
        XCTAssertTrue(try store.searchPersonMemory(confirmed, for: person, at: now).entries.isEmpty)
        XCTAssertEqual(try store.personMemory(for: person, at: now).first?.observations.first?.category, .preference)
        XCTAssertTrue(try store.personMemory(for: other, at: now).isEmpty)
        let changed = try XCTUnwrap(store.searchPersonMemory(all, for: person, at: now)
            .entries.first?.observations.first?.review)
        try store.revoke(consent)
        XCTAssertThrowsError(try store.setPersonObservationCategory(.plan, reviewing: changed, for: person, at: now))
        XCTAssertTrue(try store.personMemory(for: person, at: now).isEmpty)
    }

    func testReplyReferenceRevalidatesTheSelectedConfirmedObservation() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let person = try store.updatePerson(store.createPerson("Synthetic Sam", ownerID: scope.ownerID),
                                            organizesMemory: true, savesCopies: false, at: now)
        let other = try store.createPerson(person.name, ownerID: scope.ownerID)
        let consent = try XCTUnwrap(store.personConsent(for: person, at: now))
        let id = UUID()
        let quotation = "Please meet at the east entrance."
        let observation = MemoryObservation(category: .plan, summary: "Meet at the entrance", quotation: quotation)
        try store.saveOrganizedMemory(id, source: .imageText, text: quotation, observations: [observation],
                                      for: person, consent: consent, at: now)
        let browse = try XCTUnwrap(PersonMemoryQuery(keyword: "", category: nil))
        let pending = try XCTUnwrap(store.searchPersonMemory(browse, for: person, at: now)
            .entries.first?.observations.first?.review)
        XCTAssertThrowsError(try store.confirmedPersonObservation(reviewing: pending, for: person, at: now))

        let approvedAt = now.addingTimeInterval(1)
        try store.setPersonObservationConfirmation(true, reviewing: pending, for: person, at: approvedAt)
        let query = try XCTUnwrap(PersonMemoryQuery(keyword: "", category: nil, confirmedOnly: true))
        let approved = try XCTUnwrap(store.searchPersonMemory(query, for: person, at: approvedAt)
            .entries.first?.observations.first?.review)
        let reference = try store.confirmedPersonObservation(reviewing: approved, for: person, at: approvedAt)
        XCTAssertEqual(reference.observation, observation)
        XCTAssertEqual(reference.source, .imageText)
        XCTAssertEqual(reference.recordedAt, now)
        XCTAssertEqual(reference.confirmedAt, approvedAt)
        XCTAssertEqual(reference.expiresAt, consent.expiresAt)
        XCTAssertEqual(reference.followUp(in: .english), "Is our earlier plan still good for you?")
        XCTAssertFalse(reference.followUp(in: .traditionalChinese).contains(quotation))
        XCTAssertThrowsError(try store.confirmedPersonObservation(reviewing: approved, for: other, at: approvedAt))
        XCTAssertThrowsError(try store.confirmedPersonObservation(reviewing: approved, for: person, at: consent.expiresAt))
        let retainedOnly = try store.updatePerson(person, organizesMemory: false, savesCopies: false, at: approvedAt)
        XCTAssertNil(try store.personConsent(for: retainedOnly, at: approvedAt))
        XCTAssertThrowsError(try store.confirmedPersonObservation(reviewing: approved, for: person, at: approvedAt))
        let current = try XCTUnwrap(store.searchPersonMemory(query, for: retainedOnly, at: approvedAt)
            .entries.first?.observations.first?.review)
        XCTAssertEqual(try store.confirmedPersonObservation(reviewing: current, for: retainedOnly, at: approvedAt).observation,
                       observation)
        try store.setPersonObservationConfirmation(false, reviewing: current, for: retainedOnly, at: approvedAt)
        XCTAssertThrowsError(try store.confirmedPersonObservation(reviewing: approved, for: person, at: approvedAt))
        XCTAssertThrowsError(try store.confirmedPersonObservation(reviewing: current, for: retainedOnly, at: approvedAt))
    }

    func testPersonMemorySearchCanReachAnOlderMatchAndReauthorizesEveryPage() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let person = try store.updatePerson(store.createPerson("Synthetic target", ownerID: scope.ownerID),
                                            organizesMemory: false, savesCopies: true, at: now)
        let consent = try XCTUnwrap(store.personConsent(for: person, at: now))
        let target = UUID()
        try store.saveCopiedReply(target, text: "Earlier reply about the station", for: person, at: now)
        for offset in 1...101 {
            try store.saveCopiedReply(UUID(), text: "Unrelated synthetic reply", for: person, at: now.addingTimeInterval(Double(offset)))
        }

        let date = now.addingTimeInterval(120)
        let initialHistory = try store.personMemory(for: person, at: date)
        XCTAssertEqual(initialHistory.count, 100)
        XCTAssertFalse(initialHistory.contains { $0.id == target })
        let query = try XCTUnwrap(PersonMemoryQuery(keyword: "station", category: nil))
        let page = try store.searchPersonMemory(query, for: person, at: date)
        XCTAssertTrue(page.entries.isEmpty)
        let next = try XCTUnwrap(page.next)
        let older = try store.searchPersonMemory(query, for: person, at: date, after: next)
        XCTAssertEqual(older.entries.map(\.id), [target])
        XCTAssertNil(older.next)

        let differentQuery = try XCTUnwrap(PersonMemoryQuery(keyword: "synthetic", category: nil))
        XCTAssertThrowsError(try store.searchPersonMemory(differentQuery, for: person, at: date, after: next))
        let differentPerson = try store.updatePerson(store.createPerson(person.name, ownerID: scope.ownerID),
                                                     organizesMemory: false, savesCopies: true, at: now)
        XCTAssertThrowsError(try store.searchPersonMemory(query, for: differentPerson, at: date, after: next))
        try store.forgetPersonMemory(target, for: person, at: date)
        XCTAssertTrue(try store.searchPersonMemory(query, for: person, at: date, after: next).entries.isEmpty)
        XCTAssertTrue(try store.searchPersonMemory(query, for: person, at: consent.expiresAt, after: next).entries.isEmpty)

        let retained = UUID()
        try store.saveCopiedReply(retained, text: "Retained draft about Monday", for: person, at: date)
        let disabled = try store.updatePerson(person, organizesMemory: false, savesCopies: false, at: date)
        XCTAssertThrowsError(try store.searchPersonMemory(query, for: person, at: date, after: next))
        XCTAssertNil(try store.personConsent(for: disabled, at: date))
        let retainedQuery = try XCTUnwrap(PersonMemoryQuery(keyword: "Monday", category: .copiedReply))
        XCTAssertEqual(try store.personMemory(for: disabled, at: date).first?.id, retained)
        XCTAssertEqual(try store.searchPersonMemory(retainedQuery, for: disabled, at: date).entries.map(\.id), [retained])
        XCTAssertTrue(try store.searchPersonMemory(retainedQuery, for: disabled, at: consent.expiresAt).entries.isEmpty)
        XCTAssertThrowsError(try store.forgetPersonMemory(retained, for: disabled, at: consent.expiresAt))
        try store.forgetPersonMemory(retained, for: disabled, at: date)
        XCTAssertTrue(try store.searchPersonMemory(retainedQuery, for: disabled, at: date).entries.isEmpty)
        let enabled = try store.updatePerson(disabled, organizesMemory: false, savesCopies: true, at: date)
        XCTAssertThrowsError(try store.searchPersonMemory(query, for: enabled, at: date, after: next))
        try store.revoke(consent)
        _ = try store.optIn(for: person.scope, until: date.addingTimeInterval(60), at: date)
        XCTAssertTrue(try store.searchPersonMemory(differentQuery, for: enabled, at: date).entries.isEmpty)
    }

    func testPersonMemorySearchPagesEqualTimestampsWithoutOmissionOrDuplicates() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let person = try store.updatePerson(store.createPerson("Synthetic target", ownerID: scope.ownerID),
                                            organizesMemory: false, savesCopies: true, at: now)
        let ids = (1...25).map { _ in UUID() }
        for id in ids {
            try store.saveCopiedReply(id, text: "Synthetic reply", for: person, at: now)
        }
        let query = try XCTUnwrap(PersonMemoryQuery(keyword: "", category: .copiedReply))
        let page = try store.searchPersonMemory(query, for: person, at: now)
        let second = try store.searchPersonMemory(query, for: person, at: now, after: XCTUnwrap(page.next))
        XCTAssertEqual(page.entries.count, 20)
        XCTAssertEqual((page.entries + second.entries).map(\.id), ids.sorted { $0.uuidString > $1.uuidString })
        XCTAssertNil(second.next)
    }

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

    func testOnlyExplicitConflictPersistsAsOneUnorderedPairWithoutChangingPreferences() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let other = try store.optIn(for: PreferenceScope(ownerID: scope.ownerID, conversationID: UUID()),
                                   until: end, at: now)
        _ = try store.savePreference("Synthetic brief reply", evidenceNote: "Synthetic instruction A",
                                     for: consent, until: end, at: now)
        _ = try store.savePreference("Synthetic detailed reply", evidenceNote: "Synthetic instruction B",
                                     for: consent, until: end, at: now)
        let preferences = try store.preferences(for: consent, at: now)
        let export = try store.withPreferenceExport(for: consent, clock: { now }) { $0 }
        XCTAssertTrue(try store.preferenceConflicts(for: consent, at: now).isEmpty)
        XCTAssertThrowsError(try store.recordPreferenceConflict(preferences[0], preferences[0], for: consent, at: now))
        XCTAssertThrowsError(try store.recordPreferenceConflict(preferences[0], preferences[1], for: other, at: now))
        try store.recordPreferenceConflict(preferences[0], preferences[1], for: consent, at: now)
        let prior = try XCTUnwrap(store.preferenceConflicts(for: consent, at: now).first)
        try store.recordPreferenceConflict(preferences[1], preferences[0], for: consent, at: now)
        let reopened = try LocalPreferenceStore(url: url, key: key)
        let conflicts = try reopened.preferenceConflicts(for: consent, at: now)
        XCTAssertEqual(conflicts.count, 1)
        let current = try XCTUnwrap(conflicts.first)
        XCTAssertEqual(Set([current.first.id, current.second.id]), Set(preferences.map(\.id)))
        XCTAssertEqual(Set([current.first.evidenceID, current.second.evidenceID]), Set(preferences.map(\.evidenceID)))
        XCTAssertTrue(try reopened.preferenceConflicts(for: other, at: now).isEmpty)
        XCTAssertEqual(try reopened.withPreferenceExport(for: consent, clock: { now }) { $0 }, export)
        XCTAssertThrowsError(try reopened.removePreferenceConflict(prior, for: consent, at: now))
        try reopened.removePreferenceConflict(current, for: consent, at: now)
        XCTAssertTrue(try reopened.preferenceConflicts(for: consent, at: now).isEmpty)
        XCTAssertEqual(try reopened.withPreferenceExport(for: consent, clock: { now }) { $0 }, export)
    }

    func testConflictPaginationReachesOlderMarkersAndRemovalPreservesNewerOnes() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        for index in 0..<7 {
            _ = try store.savePreference("Synthetic preference \(index)", evidenceNote: "Synthetic source \(index)",
                                         for: consent, until: end, at: now)
        }
        let preferences = try store.preferences(for: consent, at: now)
        var index = 0
        for first in preferences.indices {
            for second in preferences.indices where second > first {
                index += 1
                let time = now.addingTimeInterval(TimeInterval(index <= 2 ? 1 : index))
                try store.recordPreferenceConflict(preferences[first], preferences[second], for: consent, at: time)
            }
        }

        let later = now.addingTimeInterval(30)
        let reopened = try LocalPreferenceStore(url: url, key: key)
        let firstPage = try reopened.preferenceConflictPage(for: consent, at: later)
        XCTAssertEqual(firstPage.conflicts.count, 20)
        let cursor = try XCTUnwrap(firstPage.next)
        let secondPage = try reopened.preferenceConflictPage(for: consent, at: later, after: cursor)
        let older = try XCTUnwrap(secondPage.conflicts.first)
        XCTAssertEqual(secondPage.conflicts.count, 1)
        XCTAssertNil(secondPage.next)
        XCTAssertEqual(cursor.recordedAt, older.recordedAt)
        XCTAssertTrue(cursor.id.first.uuidString < older.id.first.uuidString ||
                      (cursor.id.first == older.id.first && cursor.id.second.uuidString < older.id.second.uuidString))
        XCTAssertEqual(Set((firstPage.conflicts + secondPage.conflicts).map(\.id)).count, 21)

        try reopened.removePreferenceConflict(older, for: consent, at: later)
        let remaining = try reopened.preferenceConflictPage(for: consent, at: later)
        XCTAssertEqual(remaining.conflicts.map(\.id), firstPage.conflicts.map(\.id))
        XCTAssertNil(remaining.next)
        XCTAssertEqual(try reopened.preferences(for: consent, at: later).map(\.id), preferences.map(\.id))
    }

    func testConflictPageRejectsWrongScopeStaleCursorAndRevokedConsent() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let other = try store.optIn(for: PreferenceScope(ownerID: scope.ownerID, conversationID: UUID()),
                                   until: end, at: now)
        for index in 0..<3 {
            _ = try store.savePreference("Synthetic preference \(index)", evidenceNote: "Synthetic source \(index)",
                                         for: consent, until: end, at: now)
        }
        let preferences = try store.preferences(for: consent, at: now)
        try store.recordPreferenceConflict(preferences[0], preferences[1], for: consent, at: now)
        try store.recordPreferenceConflict(preferences[0], preferences[2], for: consent, at: now)
        let page = try store.preferenceConflictPage(for: consent, at: now, limit: 1)
        let cursor = try XCTUnwrap(page.next)
        XCTAssertThrowsError(try store.preferenceConflictPage(for: other, at: now, after: cursor)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .inactiveConsent)
        }

        let secondConnection = try LocalPreferenceStore(url: url, key: key)
        try secondConnection.recordPreferenceConflict(cursor.first, cursor.second, for: consent, at: now)
        XCTAssertThrowsError(try store.preferenceConflictPage(for: consent, at: now, after: cursor)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .staleConflict)
        }
        let refreshed = try store.preferenceConflictPage(for: consent, at: now, limit: 1)
        let current = try XCTUnwrap(refreshed.next)
        try secondConnection.revoke(consent)
        XCTAssertThrowsError(try store.preferenceConflictPage(for: consent, at: now, after: current)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .inactiveConsent)
        }
    }

    func testConflictSaveRejectsStaleSelectionsAndCorrectionInvalidatesCurrentConflict() throws {
        let firstStore = try LocalPreferenceStore(url: url, key: key)
        let secondStore = try LocalPreferenceStore(url: url, key: key)
        let consent = try firstStore.optIn(for: scope, until: end, at: now)
        let id = try firstStore.savePreference("Synthetic first", evidenceNote: "Synthetic first source",
                                             for: consent, until: end, at: now)
        _ = try firstStore.savePreference("Synthetic second", evidenceNote: "Synthetic second source",
                                          for: consent, until: end, at: now)
        let stalePair = try firstStore.preferences(for: consent, at: now)
        try secondStore.correctPreference(id, value: "Synthetic first correction", for: consent, at: now)
        XCTAssertThrowsError(try firstStore.recordPreferenceConflict(stalePair[0], stalePair[1], for: consent, at: now)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .stalePreference)
        }
        XCTAssertTrue(try firstStore.preferenceConflicts(for: consent, at: now).isEmpty)
        let pair = try firstStore.preferences(for: consent, at: now)
        try firstStore.recordPreferenceConflict(pair[0], pair[1], for: consent, at: now)
        XCTAssertEqual(try firstStore.preferenceConflicts(for: consent, at: now).count, 1)
        try secondStore.correctPreference(id, value: "Synthetic newer correction", for: consent, at: now)
        XCTAssertTrue(try firstStore.preferenceConflicts(for: consent, at: now).isEmpty)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM preference_conflict"), 0)
    }

    func testConflictsDisappearOnEvidenceDeletionExpiryAndConsentRevocation() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let expiry = now.addingTimeInterval(5)
        _ = try store.savePreference("Synthetic brief", evidenceNote: "Synthetic expiring source",
                                     for: consent, until: expiry, at: now)
        _ = try store.savePreference("Synthetic detailed", evidenceNote: "Synthetic stable source",
                                     for: consent, until: end, at: now)
        let pair = try store.preferences(for: consent, at: now)
        try store.recordPreferenceConflict(pair[0], pair[1], for: consent, at: now)
        let prior = try XCTUnwrap(store.preferenceConflicts(for: consent, at: now).first)
        XCTAssertTrue(try store.preferenceConflicts(for: consent, at: expiry).isEmpty)
        XCTAssertThrowsError(try store.removePreferenceConflict(prior, for: consent, at: expiry))
        XCTAssertThrowsError(try store.recordPreferenceConflict(pair[0], pair[1], for: consent, at: expiry))
        try store.purgeExpired(at: expiry)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM preference_conflict"), 0)
        _ = try store.savePreference("Synthetic third", evidenceNote: "Synthetic third source",
                                     for: consent, until: end, at: expiry)
        let nextPair = try store.preferences(for: consent, at: expiry)
        try store.recordPreferenceConflict(nextPair[0], nextPair[1], for: consent, at: expiry)
        try store.deleteEvidence(nextPair[1].evidenceID, for: consent)
        XCTAssertTrue(try store.preferenceConflicts(for: consent, at: expiry).isEmpty)
        _ = try store.savePreference("Synthetic fourth", evidenceNote: "Synthetic fourth source",
                                     for: consent, until: end, at: expiry)
        let finalPair = try store.preferences(for: consent, at: expiry)
        try store.recordPreferenceConflict(finalPair[0], finalPair[1], for: consent, at: expiry)
        try store.revoke(consent)
        XCTAssertThrowsError(try store.preferenceConflicts(for: consent, at: expiry))
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM preference_conflict"), 0)
    }

    func testConflictCiphertextCannotBeTransplantedAcrossPreferencePairs() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        for index in 1...3 {
            _ = try store.savePreference("Synthetic preference \(index)", evidenceNote: "Synthetic source \(index)",
                                         for: consent, until: end, at: now)
        }
        let preferences = try store.preferences(for: consent, at: now)
        try store.recordPreferenceConflict(preferences[0], preferences[1], for: consent, at: now)
        try store.recordPreferenceConflict(preferences[0], preferences[2], for: consent, at: now.addingTimeInterval(1))
        try execute("UPDATE preference_conflict SET payload = (SELECT payload FROM preference_conflict ORDER BY recorded_at LIMIT 1)")
        XCTAssertThrowsError(try store.preferenceConflicts(for: consent, at: now.addingTimeInterval(1))) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .unreadable)
        }
    }

    func testContextualRetrievalReturnsScopedMatchesWithEvidence() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let otherContact = PreferenceScope(ownerID: scope.ownerID, conversationID: UUID())
        let otherOwner = PreferenceScope(ownerID: UUID(), conversationID: scope.conversationID)
        let contactConsent = try store.optIn(for: otherContact, until: end, at: now)
        let ownerConsent = try store.optIn(for: otherOwner, until: end, at: now)
        let source = try store.addEvidence("合成偏好來源：排程", for: consent, until: end, at: now)
        let first = try store.savePreference("Keep the reply short.", evidenceID: source, for: consent, until: end, at: now)
        let later = now.addingTimeInterval(1)
        let second = try store.savePreference("排程先確認時間", evidenceNote: "合成偏好來源",
                                              for: consent, until: end, at: later)
        _ = try store.savePreference("Call instead.", evidenceNote: "Synthetic comparison",
                                    for: consent, until: end, at: later)
        for wrong in [contactConsent, ownerConsent] {
            _ = try store.savePreference("排程保留到明天", evidenceNote: "其他合成來源",
                                        for: wrong, until: end, at: later)
        }

        let asOf = later.addingTimeInterval(1)
        let matches = try store.retrievePreferences(matching: " 排程 ", for: consent, at: asOf, limit: 4)
        XCTAssertEqual(matches.map(\.preference.id), [second, first])
        XCTAssertEqual(matches.map(\.scope), [scope, scope])
        XCTAssertEqual(matches.map(\.field), [.preference, .evidence])
        XCTAssertEqual(matches.last?.preference.evidenceID, source)
        XCTAssertEqual(matches.last?.preference.evidenceRecordedAt, now)
        XCTAssertEqual(matches.last?.preference.expiresAt, end)
        XCTAssertEqual(try store.retrievePreferences(matching: "排程", for: consent, at: asOf, limit: 1)
            .map(\.preference.id), [second])
        XCTAssertEqual(try store.retrievePreferences(matching: "reply short", for: consent, at: asOf)
            .map(\.preference.id), [first])
        XCTAssertThrowsError(try store.retrievePreferences(matching: " ", for: consent, at: asOf))
        XCTAssertThrowsError(try store.retrievePreferences(matching: "排程", for: consent, at: asOf, limit: 0))
    }

    func testContextualRetrievalExcludesExpiredAndMissingEvidenceAfterReopen() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let expiry = now.addingTimeInterval(4)
        let expiring = try store.savePreference("Synthetic plan", evidenceNote: "Synthetic short-lived source",
                                                for: consent, until: expiry, at: now)
        let missing = try store.addEvidence("Synthetic source that will be unavailable", for: consent, until: end, at: now)
        _ = try store.savePreference("Synthetic plan", evidenceID: missing, for: consent, until: end, at: now)
        let current = try store.savePreference("Synthetic plan", evidenceNote: "Synthetic current source",
                                               for: consent, until: end, at: now)
        try execute("DELETE FROM evidence WHERE id = '\(missing.uuidString)'")

        let reopened = try LocalPreferenceStore(url: url, key: key)
        XCTAssertEqual(Set(try reopened.retrievePreferences(matching: "PLAN", for: consent, at: now)
            .map(\.preference.id)), [expiring, current])
        XCTAssertEqual(try reopened.retrievePreferences(matching: "plan", for: consent, at: expiry)
            .map(\.preference.id), [current])
        XCTAssertThrowsError(try reopened.retrievePreferences(matching: "plan", for: consent, at: end)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .inactiveConsent)
        }
        try reopened.revoke(consent)
        XCTAssertThrowsError(try store.retrievePreferences(matching: "plan", for: consent, at: now))
    }

    func testPersonMemoryExportPreservesSourceAndIndividualReviewWithoutOtherPeople() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let person = try store.updatePerson(store.createPerson("Synthetic Sam", ownerID: scope.ownerID),
                                            organizesMemory: true, savesCopies: true, at: now)
        let consent = try XCTUnwrap(store.personConsent(for: person, at: now))
        for owner in [scope.ownerID, UUID()] {
            let other = try store.updatePerson(store.createPerson(person.name, ownerID: owner),
                                                organizesMemory: false, savesCopies: true, at: now)
            try store.saveCopiedReply(UUID(), text: "Synthetic different contact", for: other, at: now)
        }
        let id = UUID()
        let observations = [
            MemoryObservation(category: .plan, summary: "Meet at the station", quotation: "At the station?"),
            MemoryObservation(category: .preference, summary: "Send a text", quotation: "Text me first."),
        ]
        try store.saveOrganizedMemory(id, source: .imageText, text: "At the station? Text me first.",
                                      observations: observations, for: person, consent: consent, at: now)
        let query = try XCTUnwrap(PersonMemoryQuery(keyword: "", category: .plan))
        let selected = try XCTUnwrap(store.searchPersonMemory(query, for: person, at: now).entries.first?.observations.first?.review)
        let confirmedAt = now.addingTimeInterval(0.125)
        try store.setPersonObservationConfirmation(true, reviewing: selected, for: person, at: confirmedAt)
        let copy = UUID()
        try store.saveCopiedReply(copy, text: "Synthetic copied reply", for: person, at: confirmedAt)
        let retained = try store.updatePerson(person, organizesMemory: false, savesCopies: false, at: confirmedAt)
        let reopened = try LocalPreferenceStore(url: url, key: key)

        XCTAssertThrowsError(try reopened.withPersonMemoryExport(for: retained, consent: consent, clock: { now }) { _ in
            XCTFail("A confirmation recorded after the current wall-clock time reached publication.")
        })
        let data = try reopened.withPersonMemoryExport(for: retained, consent: consent, clock: { confirmedAt }) { $0 }
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["format", "personID", "records"])
        XCTAssertEqual(payload["format"] as? String, "replykit-person-memory/v1")
        XCTAssertEqual(payload["personID"] as? String, person.id.uuidString)
        let records = try XCTUnwrap(payload["records"] as? [[String: Any]])
        XCTAssertEqual(records.compactMap { $0["id"] as? String }, [copy.uuidString, id.uuidString])
        XCTAssertEqual(records[0]["source"] as? String, "copiedReply")
        XCTAssertEqual(records[1]["source"] as? String, "imageText")
        XCTAssertEqual(records[1]["recordedAt"] as? Double, now.timeIntervalSince1970)
        XCTAssertEqual(records[1]["expiresAt"] as? Double, consent.expiresAt.timeIntervalSince1970)
        let entries = try XCTUnwrap(records[1]["observations"] as? [[String: Any]])
        XCTAssertEqual(entries.compactMap { $0["category"] as? String }, ["plan", "preference"])
        XCTAssertEqual(entries.compactMap { $0["summary"] as? String }, observations.map { $0.summary })
        XCTAssertEqual(entries.compactMap { $0["quotation"] as? String }, observations.map { $0.quotation })
        XCTAssertEqual(entries[0]["confirmedAt"] as? Double, confirmedAt.timeIntervalSince1970)
        XCTAssertNil(entries[1]["confirmedAt"])
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(person.name))
    }

    func testPersonMemoryExportDeniesStalePersonConsentAndClockBeforePublishing() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let person = try store.updatePerson(store.createPerson("Synthetic", ownerID: scope.ownerID),
                                            organizesMemory: false, savesCopies: true, at: now)
        let other = try store.updatePerson(store.createPerson(person.name, ownerID: scope.ownerID),
                                            organizesMemory: false, savesCopies: true, at: now)
        let consent = try XCTUnwrap(store.personConsent(for: person, at: now))
        let id = UUID()
        try store.saveCopiedReply(id, text: "Synthetic reply", for: person, at: now)
        let reviewed = try store.updatePerson(person, organizesMemory: false, savesCopies: false, at: now)

        for candidate in [other, person] {
            XCTAssertThrowsError(try store.withPersonMemoryExport(for: candidate, consent: consent, clock: { now }) { _ in
                XCTFail("An out-of-scope or stale profile reached publication.")
            })
        }
        let unapprovedFile = directory.appending(path: "unapproved-export.json")
        for changedClock in [consent.expiresAt, now.addingTimeInterval(-1)] {
            var clock = [now, changedClock].makeIterator()
            XCTAssertThrowsError(try store.withPersonMemoryExport(
                for: reviewed, consent: consent, clock: { clock.next() ?? changedClock }
            ) { data in try data.write(to: unapprovedFile) })
            XCTAssertFalse(FileManager.default.fileExists(atPath: unapprovedFile.path))
        }
        try withDatabase { connection in
            try store.withPersonMemoryExport(for: reviewed, consent: consent, clock: { now }) { _ in
                XCTAssertEqual(sqlite3_exec(connection, "DELETE FROM person_memory", nil, nil, nil), SQLITE_BUSY)
                XCTAssertEqual(sqlite3_exec(connection, "DELETE FROM local_person", nil, nil, nil), SQLITE_BUSY)
                XCTAssertEqual(sqlite3_exec(connection, "DELETE FROM memory_consent", nil, nil, nil), SQLITE_BUSY)
            }
        }
        try store.revoke(consent)
        _ = try store.optIn(for: reviewed.scope, until: end, at: now)
        XCTAssertThrowsError(try store.withPersonMemoryExport(for: reviewed, consent: consent, clock: { now }) { _ in
            XCTFail("Revoked consent reached publication.")
        })
    }

    func testPersonMemoryExportRejectsRecordAndEncodedSizeLimitsWithoutPartialSuccess() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let person = try store.updatePerson(store.createPerson("Synthetic", ownerID: scope.ownerID),
                                            organizesMemory: true, savesCopies: true, at: now)
        let consent = try XCTUnwrap(store.personConsent(for: person, at: now))
        let quote = String(repeating: "\\", count: 300)
        let summary = String(repeating: "\\", count: 420)
        let observations = [MemoryObservation.Category.plan, .preference, .boundary, .other].map {
            MemoryObservation(category: $0, summary: summary, quotation: quote)
        }
        for _ in 0..<100 {
            try store.saveOrganizedMemory(UUID(), source: .text, text: quote, observations: observations,
                                          for: person, consent: consent, at: now)
        }
        XCTAssertThrowsError(try store.withPersonMemoryExport(for: person, consent: consent, clock: { now }) { _ in
            XCTFail("An oversized JSON payload reached publication.")
        }) { XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .exportTooLarge) }

        for record in try store.personMemory(for: person, at: now) {
            try store.forgetPersonMemory(record.id, for: person, at: now)
        }
        for _ in 0..<100 {
            try store.saveCopiedReply(UUID(), text: "Synthetic record", for: person, at: now)
        }
        let data = try store.withPersonMemoryExport(for: person, consent: consent, clock: { now }) { $0 }
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual((payload["records"] as? [Any])?.count, 100)

        try store.saveCopiedReply(UUID(), text: "Synthetic extra record", for: person, at: now)
        XCTAssertThrowsError(try store.withPersonMemoryExport(for: person, consent: consent, clock: { now }) { _ in
            XCTFail("An oversized batch reached publication.")
        }) { XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .exportTooLarge) }
    }

    func testPreferenceExportContainsOnlyCurrentEvidenceFromTheRequestedScope() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let otherScope = PreferenceScope(ownerID: scope.ownerID, conversationID: UUID())
        let other = try store.optIn(for: otherScope, until: end, at: now)
        _ = try store.savePreference("Other contact", evidenceNote: "Private cross-contact fixture",
                                     for: other, until: end, at: now)
        let expiry = now.addingTimeInterval(1)
        _ = try store.savePreference("Expired", evidenceNote: "Expired fixture",
                                     for: consent, until: expiry, at: now)
        let recordedAt = now.addingTimeInterval(0.125)
        let evidence = try store.addEvidence("使用者明確指定", for: consent, until: end, at: recordedAt)
        let id = try store.savePreference("先確認時間", evidenceID: evidence, for: consent, until: end, at: recordedAt)

        let data = try store.withPreferenceExport(for: consent, clock: { expiry }) { $0 }
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(result.keys), ["format", "conversationID", "preferences"])
        XCTAssertEqual(result["format"] as? String, "replykit-preferences/v1")
        XCTAssertEqual(result["conversationID"] as? String, scope.conversationID.uuidString)
        let preferences = try XCTUnwrap(result["preferences"] as? [[String: Any]])
        XCTAssertEqual(preferences.count, 1)
        let preference = try XCTUnwrap(preferences.first)
        XCTAssertEqual(Set(preference.keys), ["id", "value", "evidenceID", "evidenceNote", "evidenceRecordedAt", "expiresAt"])
        XCTAssertEqual(preference["id"] as? String, id.uuidString)
        XCTAssertEqual(preference["value"] as? String, "先確認時間")
        XCTAssertEqual(preference["evidenceID"] as? String, evidence.uuidString)
        XCTAssertEqual(preference["evidenceNote"] as? String, "使用者明確指定")
        XCTAssertEqual(preference["evidenceRecordedAt"] as? Double, recordedAt.timeIntervalSince1970)
        XCTAssertEqual(preference["expiresAt"] as? Double, end.timeIntervalSince1970)
        XCTAssertEqual(try store.withPreferenceExport(for: consent, clock: { expiry }) { $0 }, data)
        XCTAssertThrowsError(try store.withPreferenceExport(for: consent, clock: { end }) { $0 }) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .inactiveConsent)
        }
        try store.revoke(consent)
        XCTAssertThrowsError(try store.withPreferenceExport(for: consent, clock: { expiry }) { $0 }) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .inactiveConsent)
        }
    }

    func testPreferenceExportBlocksConcurrentDeletionAndChecksExpiryAtPublication() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let itemExpiry = now.addingTimeInterval(30)
        let id = try store.savePreference("Synthetic temporary preference", evidenceNote: "Synthetic source",
                                          for: consent, until: itemExpiry, at: now)

        var times = [now, itemExpiry].makeIterator()
        XCTAssertThrowsError(try store.withPreferenceExport(for: consent, clock: { times.next() ?? itemExpiry }) { _ in
            XCTFail("Expired evidence reached the file writer.")
        })

        try withDatabase { otherConnection in
            try store.withPreferenceExport(for: consent, clock: { now }) { _ in
                XCTAssertEqual(sqlite3_exec(otherConnection, "DELETE FROM evidence", nil, nil, nil), SQLITE_BUSY)
            }
        }
        try store.deletePreference(id, for: consent)
        let data = try store.withPreferenceExport(for: consent, clock: { now }) { $0 }
        let output = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual((output["preferences"] as? [Any])?.count, 0)
    }

    func testCommunicationGoalExportMatchesGoldenAndPreservesThePreferenceEnvelope() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let alternateScopes = [
            PreferenceScope(ownerID: scope.ownerID, conversationID: UUID()),
            PreferenceScope(ownerID: UUID(), conversationID: scope.conversationID),
        ]
        for alternateScope in alternateScopes {
            let other = try store.optIn(for: alternateScope, until: end, at: now)
            _ = try store.saveCommunicationGoal("Synthetic other scope", evidenceNote: "Synthetic other evidence",
                                                 for: other, until: end, at: now)
        }
        _ = try store.savePreference("Synthetic preference", evidenceNote: "Synthetic preference evidence",
                                     for: consent, until: end, at: now)
        let before = try store.withPreferenceExport(for: consent, clock: { now }) { $0 }
        _ = try store.saveCommunicationGoal("Synthetic expired", evidenceNote: "Synthetic expired evidence",
                                             for: consent, until: now.addingTimeInterval(1), at: now)
        let id = try store.saveCommunicationGoal("Synthetic original", evidenceNote: "Synthetic original evidence",
                                                 for: consent, until: end, at: now)
        let original = try XCTUnwrap(store.communicationGoals(for: consent, at: now).first { $0.id == id })
        try store.correctCommunicationGoal(id, expectedEvidenceID: original.evidenceID, value: "Synthetic revised goal",
                                           evidenceNote: "Synthetic revised evidence", for: consent, at: now.addingTimeInterval(0.25))
        let exportedAt = now.addingTimeInterval(2)
        let reopened = try LocalPreferenceStore(url: url, key: key)
        let current = try XCTUnwrap(reopened.communicationGoals(for: consent, at: exportedAt).first)
        let actual = try reopened.withCommunicationGoalExport(for: consent, clock: { exportedAt }) { $0 }
        let expected = #"{"conversationID":"\#(scope.conversationID.uuidString)","format":"replykit-communication-goals\/v1","goals":[{"evidenceID":"\#(current.evidenceID.uuidString)","evidenceNote":"Synthetic revised evidence","evidenceRecordedAt":1800000000.25,"expiresAt":1800000060,"id":"\#(id.rawValue.uuidString)","source":"userDeclared","value":"Synthetic revised goal"}]}"#
        XCTAssertEqual(actual, Data(expected.utf8))
        XCTAssertEqual(try reopened.withPreferenceExport(for: consent, clock: { exportedAt }) { $0 }, before)
    }

    func testCommunicationGoalExportHoldsConsentAndEvidenceUntilPublication() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let expiresAt = now.addingTimeInterval(30)
        let id = try store.saveCommunicationGoal("Synthetic temporary goal", evidenceNote: "Synthetic evidence",
                                                 for: consent, until: expiresAt, at: now)
        let goal = try XCTUnwrap(store.communicationGoals(for: consent, at: now).first)
        let other = try LocalPreferenceStore(url: url, key: key)

        var clock = [now, expiresAt].makeIterator()
        XCTAssertThrowsError(try store.withCommunicationGoalExport(for: consent, clock: { clock.next() ?? expiresAt }) { _ in
            XCTFail("Expired goal evidence reached publication.")
        })
        try withDatabase { connection in
            try other.withCommunicationGoalExport(for: consent, clock: { now }) { _ in
                XCTAssertEqual(sqlite3_exec(connection, "DELETE FROM communication_goal", nil, nil, nil), SQLITE_BUSY)
                XCTAssertEqual(sqlite3_exec(connection, "DELETE FROM memory_consent", nil, nil, nil), SQLITE_BUSY)
            }
        }
        try store.deleteCommunicationGoal(id, expectedEvidenceID: goal.evidenceID, for: consent, at: now)
        try execute("INSERT INTO communication_goal SELECT owner, conversation, revision, created_at, expires_at, payload FROM memory_consent")
        XCTAssertThrowsError(try other.withCommunicationGoalExport(for: consent, clock: { now }) { _ in
            XCTFail("Unauthenticated goal evidence reached publication.")
        })
        try store.revoke(consent)
        XCTAssertThrowsError(try other.withCommunicationGoalExport(for: consent, clock: { now }) { _ in
            XCTFail("Revoked memory reached publication.")
        })
    }

    func testForgettingOnePreferenceKeepsSharedEvidenceUntilTheLastReference() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let evidence = try store.addEvidence("Synthetic shared timing", for: consent, until: end, at: now)
        let retired = try store.savePreference("Synthetic weekday messaging", evidenceID: evidence,
                                              for: consent, until: end, at: now)
        let retained = try store.savePreference("Synthetic weekend messaging", evidenceID: evidence,
                                               for: consent, until: end, at: now)
        try store.deletePreference(retired, for: consent)

        let reopened = try LocalPreferenceStore(url: url, key: key)
        XCTAssertEqual(try reopened.retrievePreferences(matching: "weekday", for: consent, at: now).count, 0)
        XCTAssertEqual(try reopened.retrievePreferences(matching: "shared timing", for: consent, at: now)
            .map(\.preference.id), [retained])
        let data = try reopened.withPreferenceExport(for: consent, clock: { now }) { $0 }
        let output = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let preferences = try XCTUnwrap(output["preferences"] as? [[String: Any]])
        XCTAssertEqual(preferences.compactMap { $0["id"] as? String }, [retained.uuidString])

        try reopened.deletePreference(retained, for: consent)
        XCTAssertEqual(try scalar("SELECT count(*) FROM evidence"), 0)
    }

    func testForgettingRequiresReconfirmationWhenEvidenceGainsDependents() throws {
        let viewer = try LocalPreferenceStore(url: url, key: key)
        let writer = try LocalPreferenceStore(url: url, key: key)
        let consent = try viewer.optIn(for: scope, until: end, at: now)
        let source = try writer.addEvidence("Synthetic shared source", for: consent, until: end, at: now)
        let first = try writer.savePreference("Synthetic first", evidenceID: source,
                                              for: consent, until: end, at: now)
        let shown = try XCTUnwrap(viewer.preferences(for: consent, at: now).first)
        let preview = try viewer.reviewPreferenceEvidence(shown, for: consent, at: now)
        XCTAssertEqual(preview.preferenceCount, 1)

        let second = try writer.savePreference("Synthetic second", evidenceID: source,
                                               for: consent, until: end, at: now)
        XCTAssertThrowsError(try viewer.forget(preview, removing: .evidenceAndDependents, for: consent, at: now)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .stalePreference)
        }
        XCTAssertEqual(Set(try viewer.preferences(for: consent, at: now).map(\.id)), [first, second])

        try viewer.forget(preview, removing: .preferenceOnly, for: consent, at: now)
        let reopened = try LocalPreferenceStore(url: url, key: key)
        let remaining = try XCTUnwrap(reopened.preferences(for: consent, at: now).first)
        XCTAssertEqual(remaining.id, second)
        XCTAssertEqual(remaining.evidenceID, source)
        let third = try reopened.savePreference("Synthetic third", evidenceID: source,
                                                for: consent, until: end, at: now)
        let beforeRevision = try reopened.reviewPreferenceEvidence(remaining, for: consent, at: now)
        try writer.correctPreference(third, value: "Synthetic third revised", for: consent, at: now)
        XCTAssertThrowsError(try reopened.forget(beforeRevision, removing: .evidenceAndDependents, for: consent, at: now)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .stalePreference)
        }
        XCTAssertEqual(Set(try viewer.preferences(for: consent, at: now).map(\.id)), [second, third])
        let refreshed = try reopened.reviewPreferenceEvidence(remaining, for: consent, at: now)
        XCTAssertEqual(refreshed.preferenceCount, 2)
        try reopened.forget(refreshed, removing: .evidenceAndDependents, for: consent, at: now)
        XCTAssertTrue(try viewer.retrievePreferences(matching: "Synthetic", for: consent, at: now).isEmpty)
        let exported = try viewer.withPreferenceExport(for: consent, clock: { self.now }) { $0 }
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: exported) as? [String: Any])
        XCTAssertTrue(try XCTUnwrap(envelope["preferences"] as? [[String: Any]]).isEmpty)
    }

    func testForgettingRejectsAChangedViewAndAnOldConsent() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let id = try store.savePreference("Synthetic displayed", evidenceNote: "Synthetic evidence",
                                          for: consent, until: end, at: now)
        let shown = try XCTUnwrap(store.preferences(for: consent, at: now).first)
        let preview = try store.reviewPreferenceEvidence(shown, for: consent, at: now)
        try store.correctPreference(id, value: "Synthetic revised", for: consent, at: now)

        XCTAssertThrowsError(try store.reviewPreferenceEvidence(shown, for: consent, at: now)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .stalePreference)
        }
        for removal in [PreferenceEvidenceReview.Removal.preferenceOnly, .evidenceAndDependents] {
            XCTAssertThrowsError(try store.forget(preview, removing: removal, for: consent, at: now)) {
                XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .stalePreference)
            }
        }
        let revised = try XCTUnwrap(store.preferences(for: consent, at: now).first)
        XCTAssertEqual(revised.value, "Synthetic revised")
        let confirmed = try store.reviewPreferenceEvidence(revised, for: consent, at: now)

        let otherScope = PreferenceScope(ownerID: scope.ownerID, conversationID: UUID())
        let otherConsent = try store.optIn(for: otherScope, until: end, at: now)
        XCTAssertThrowsError(try store.forget(confirmed, removing: .preferenceOnly, for: otherConsent, at: now)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .inactiveConsent)
        }
        XCTAssertThrowsError(try store.forget(confirmed, removing: .evidenceAndDependents, for: consent, at: end)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .inactiveConsent)
        }
        XCTAssertEqual(try store.preferences(for: consent, at: now).map(\.id), [id])

        try store.revoke(consent)
        let renewed = try store.optIn(for: scope, until: end, at: now)
        _ = try store.savePreference("Synthetic renewed", evidenceNote: "Synthetic renewal",
                                     for: renewed, until: end, at: now)
        XCTAssertThrowsError(try store.forget(confirmed, removing: .evidenceAndDependents, for: renewed, at: now)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .inactiveConsent)
        }
        XCTAssertEqual(try store.preferences(for: renewed, at: now).map(\.value), ["Synthetic renewed"])
    }

    func testForgettingRechecksFutureAndExpiredDependents() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let source = try store.addEvidence("Synthetic shared source", for: consent, until: end, at: now)
        _ = try store.savePreference("Synthetic target", evidenceID: source, for: consent, until: end, at: now)
        let shown = try XCTUnwrap(store.preferences(for: consent, at: now).first)
        let shownAt = now.addingTimeInterval(1)
        let expiry = now.addingTimeInterval(2)
        _ = try store.savePreference("Synthetic later dependent", evidenceID: source,
                                     for: consent, until: expiry, at: shownAt)
        XCTAssertThrowsError(try store.reviewPreferenceEvidence(shown, for: consent, at: now)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .stalePreference)
        }
        let preview = try store.reviewPreferenceEvidence(shown, for: consent, at: shownAt)
        XCTAssertEqual(preview.preferenceCount, 2)
        XCTAssertThrowsError(try store.forget(preview, removing: .evidenceAndDependents, for: consent, at: expiry)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .stalePreference)
        }
        let refreshed = try store.reviewPreferenceEvidence(shown, for: consent, at: expiry)
        XCTAssertEqual(refreshed.preferenceCount, 1)
        try store.forget(refreshed, removing: .evidenceAndDependents, for: consent, at: expiry)
        XCTAssertTrue(try store.preferences(for: consent, at: expiry).isEmpty)
    }

    func testCorrectingEvidenceAtomicallyInvalidatesDerivedPreferences() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let otherContact = PreferenceScope(ownerID: scope.ownerID, conversationID: UUID())
        let other = try store.optIn(for: otherContact, until: end, at: now)
        let source = try store.addEvidence("Synthetic initial evidence", for: consent, until: end, at: now)
        let first = try store.savePreference("Synthetic first", evidenceID: source, for: consent, until: end, at: now)
        let second = try store.savePreference("Synthetic second", evidenceID: source, for: consent, until: end, at: now)
        let unrelated = try store.savePreference("Synthetic independent", evidenceNote: "Other source",
                                                 for: consent, until: end, at: now)

        XCTAssertThrowsError(try store.correctEvidence(source, note: "Wrong contact", for: other, at: now))
        XCTAssertThrowsError(try store.correctEvidence(source, note: "   ", for: consent, at: now))
        XCTAssertEqual(Set(try store.retrievePreferences(matching: "initial", for: consent, at: now)
            .map(\.preference.id)), [first, second])

        let correctionTime = now.addingTimeInterval(1)
        try execute("""
            CREATE TRIGGER reject_replacement BEFORE DELETE ON evidence
            WHEN OLD.id = '\(source.uuidString)' BEGIN SELECT RAISE(ABORT, 'selection fixture'); END
            """)
        XCTAssertThrowsError(try store.correctEvidence(source, note: "Synthetic corrected evidence",
                                                       for: consent, at: correctionTime))
        XCTAssertEqual(try scalar("SELECT count(*) FROM evidence"), 2)
        XCTAssertEqual(Set(try store.preferences(for: consent, at: correctionTime).map(\.id)), [first, second, unrelated])
        try execute("DROP TRIGGER reject_replacement")

        let replacement = try store.correctEvidence(source, note: "Synthetic corrected evidence",
                                                    for: consent, at: correctionTime)
        XCTAssertNotEqual(replacement, source)
        let reopened = try LocalPreferenceStore(url: url, key: key)
        XCTAssertEqual(try reopened.preferences(for: consent, at: correctionTime).map(\.id), [unrelated])
        XCTAssertTrue(try reopened.retrievePreferences(matching: "initial", for: consent, at: correctionTime).isEmpty)
        XCTAssertThrowsError(try reopened.savePreference("Stale", evidenceID: source,
                                                         for: consent, until: end, at: correctionTime))
        XCTAssertThrowsError(try reopened.savePreference("Outlives source", evidenceID: replacement,
                                                         for: consent, until: end.addingTimeInterval(1), at: correctionTime))
        let corrected = try reopened.savePreference("Synthetic confirmed preference", evidenceID: replacement,
                                                    for: consent, until: end, at: correctionTime)
        let retrieved = try XCTUnwrap(reopened.retrievePreferences(matching: "corrected", for: consent,
                                                                    at: correctionTime).first)
        XCTAssertEqual(retrieved.preference.id, corrected)
        XCTAssertEqual(retrieved.preference.evidenceRecordedAt, correctionTime)
        XCTAssertEqual(retrieved.preference.evidenceID, replacement)
    }

    func testEvidenceReplacementRefusesDependentsChangedAfterReview() throws {
        let editor = try LocalPreferenceStore(url: url, key: key)
        let writer = try LocalPreferenceStore(url: url, key: key)
        let consent = try editor.optIn(for: scope, until: end, at: now)
        let source = try writer.addEvidence("Synthetic earlier evidence", for: consent, until: end, at: now)
        let selected = try writer.savePreference("Synthetic selected", evidenceID: source,
                                                 for: consent, until: end, at: now)
        let shown = try XCTUnwrap(editor.preferences(for: consent, at: now).first)
        let review = try editor.reviewPreferenceEvidence(shown, for: consent, at: now)
        XCTAssertEqual(review.preferenceCount, 1)

        let sibling = try writer.savePreference("Synthetic newly linked", evidenceID: source,
                                                for: consent, until: end, at: now)
        XCTAssertThrowsError(try editor.replaceEvidenceForPreference(
            review, value: "Synthetic proposed", note: "Synthetic replacement", for: consent, at: now
        )) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .stalePreference)
        }
        let reopened = try LocalPreferenceStore(url: url, key: key)
        let retained = try reopened.preferences(for: consent, at: now)
        XCTAssertEqual(Set(retained.map(\.id)), [selected, sibling])
        XCTAssertTrue(retained.allSatisfy { $0.evidenceID == source })
        XCTAssertTrue(try reopened.retrievePreferences(matching: "replacement", for: consent, at: now).isEmpty)

        let updatedReview = try reopened.reviewPreferenceEvidence(shown, for: consent, at: now)
        XCTAssertEqual(updatedReview.preferenceCount, 2)
        try writer.correctPreference(sibling, value: "Synthetic previously linked and edited", for: consent, at: now)
        XCTAssertThrowsError(try reopened.replaceEvidenceForPreference(
            updatedReview, value: "Synthetic proposed", note: "Synthetic replacement", for: consent, at: now
        )) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .stalePreference)
        }
        XCTAssertEqual(Set(try reopened.preferences(for: consent, at: now).map(\.id)), [selected, sibling])

        let anotherConversation = PreferenceScope(ownerID: scope.ownerID, conversationID: UUID())
        let otherConsent = try writer.optIn(for: anotherConversation, until: end, at: now)
        let confirmed = try reopened.reviewPreferenceEvidence(shown, for: consent, at: now)
        XCTAssertThrowsError(try reopened.replaceEvidenceForPreference(
            confirmed, value: "Synthetic proposed", note: "Synthetic replacement", for: otherConsent, at: now
        )) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .inactiveConsent)
        }
        let replacement = try reopened.replaceEvidenceForPreference(
            confirmed, value: "Synthetic proposed", note: "Synthetic replacement", for: consent, at: now
        )
        XCTAssertEqual(try editor.preferences(for: consent, at: now).map(\.id), [replacement])
        XCTAssertTrue(try editor.retrievePreferences(matching: "earlier evidence", for: consent, at: now).isEmpty)
        let exported = try editor.withPreferenceExport(for: consent, clock: { self.now }) { $0 }
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: exported) as? [String: Any])
        let rows = try XCTUnwrap(envelope["preferences"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["evidenceNote"] as? String }, ["Synthetic replacement"])
    }

    func testReconfirmedPreferenceKeepsExpiryAndRejectsImplicitReconfirmation() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let source = try store.addEvidence("Synthetic old basis", for: consent, until: end, at: now)
        let priorExpiry = now.addingTimeInterval(30)
        let chosen = try store.savePreference("Synthetic chosen", evidenceID: source,
                                              for: consent, until: priorExpiry, at: now)
        let sibling = try store.savePreference("Synthetic sibling", evidenceID: source,
                                               for: consent, until: end, at: now)
        let correctionTime = now.addingTimeInterval(10)
        let shown = try XCTUnwrap(store.preferences(for: consent, at: correctionTime).first { $0.id == chosen })
        let review = try store.reviewPreferenceEvidence(shown, for: consent, at: correctionTime)
        XCTAssertThrowsError(try store.replaceEvidenceForPreference(
            review, value: " ", note: "Synthetic correction", for: consent, at: correctionTime
        ))
        XCTAssertEqual(Set(try store.preferences(for: consent, at: correctionTime).map(\.id)), [chosen, sibling])
        XCTAssertEqual(try scalar("SELECT count(*) FROM evidence"), 1)

        let replacement = try store.replaceEvidenceForPreference(
            review, value: "Synthetic explicitly reconfirmed", note: "Synthetic correction",
            for: consent, at: correctionTime
        )
        XCTAssertNotEqual(replacement, chosen)
        let listed = try store.preferences(for: consent, at: correctionTime)
        XCTAssertEqual(listed.map(\.id), [replacement])
        XCTAssertEqual(listed.first?.value, "Synthetic explicitly reconfirmed")
        XCTAssertEqual(listed.first?.evidenceNote, "Synthetic correction")
        XCTAssertNotEqual(listed.first?.evidenceID, source)
        XCTAssertEqual(listed.first?.evidenceRecordedAt, correctionTime)
        XCTAssertEqual(listed.first?.expiresAt, priorExpiry)
        XCTAssertTrue(try store.preferences(for: consent, at: priorExpiry).isEmpty)
        XCTAssertThrowsError(try store.replaceEvidenceForPreference(
            review, value: "Stale", note: "Retired basis", for: consent, at: correctionTime
        )) { XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .missingPreference) }
    }

    func testBoundedLookupStopsAtVerifiedMatchesAndRejectsUnreadableCandidatesWhenNeeded() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let older = try store.savePreference("Synthetic plan old", evidenceNote: "Synthetic old source",
                                             for: consent, until: end, at: now)
        let later = now.addingTimeInterval(1)
        let newest = try store.savePreference("Synthetic plan new", evidenceNote: "Synthetic new source",
                                              for: consent, until: end, at: later)
        _ = try store.savePreference("Synthetic recent unrelated entry", evidenceNote: "Synthetic unrelated source",
                                    for: consent, until: end, at: later.addingTimeInterval(1))
        try execute("UPDATE preference SET payload = zeroblob(28) WHERE id = '\(older.uuidString)'")

        let asOf = later.addingTimeInterval(2)
        XCTAssertEqual(try store.retrievePreferences(matching: "plan", for: consent, at: asOf, limit: 1)
            .map(\.preference.id), [newest])
        XCTAssertThrowsError(try store.retrievePreferences(matching: "plan", for: consent, at: asOf, limit: 2)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .unreadable)
        }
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
        XCTAssertEqual(try scalar("PRAGMA user_version"), 5)
        _ = try store.optIn(for: scope, until: end, at: now)
        _ = try LocalPreferenceStore(url: url, key: key)
        XCTAssertEqual(try scalar("SELECT count(*) FROM memory_consent"), 1)
        try execute("PRAGMA user_version = 77")
        XCTAssertThrowsError(try LocalPreferenceStore(url: url, key: key))
        XCTAssertEqual(try scalar("PRAGMA user_version"), 77)
        XCTAssertEqual(try scalar("SELECT count(*) FROM memory_consent"), 1)
    }

    func testScreenshotImportMigrationPreservesPeopleAndRollsBackInterruptedCreation() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let current = try store.updatePerson(
            store.createPerson("Existing synthetic person", ownerID: scope.ownerID),
            organizesMemory: true, savesCopies: false, at: now
        )
        let consent = try XCTUnwrap(store.personConsent(for: current, at: now))
        let legacyMemory = UUID()
        try store.saveOrganizedMemory(legacyMemory, source: .imageText, text: "At three?",
                                      observations: [.init(category: .plan, summary: "Meet at three", quotation: "At three?")],
                                      for: current, consent: consent, at: now)
        try execute("DROP TABLE screenshot_import_receipt; PRAGMA user_version = 4")
        XCTAssertThrowsError(try LocalPreferenceStore(url: url, key: SymmetricKey(size: .bits256)))
        XCTAssertEqual(try scalar("PRAGMA user_version"), 4)

        let upgraded = try LocalPreferenceStore(url: url, key: key)
        XCTAssertEqual(try scalar("PRAGMA user_version"), 5)
        XCTAssertEqual(try upgraded.personMemory(for: current, at: now).map(\.id), [legacyMemory])
        let update = ScreenshotPersonUpdate(id: UUID(), personID: UUID(), revision: UUID(), recordedAt: now,
                                            observations: [], confirmedExcerpt: "A newly confirmed excerpt",
                                            newPersonName: "New synthetic person")
        try execute("CREATE TRIGGER fail_screenshot_import BEFORE INSERT ON person_memory BEGIN SELECT RAISE(ABORT, 'test rollback'); END")
        XCTAssertThrowsError(try upgraded.importScreenshotPerson(update, ownerID: scope.ownerID, at: now))
        XCTAssertEqual(try upgraded.people(ownerID: scope.ownerID).map(\.id), [current.id])
        XCTAssertEqual(try scalar("SELECT count(*) FROM memory_consent"), 1)
        XCTAssertEqual(try scalar("SELECT count(*) FROM screenshot_import_receipt"), 0)
        try execute("DROP TRIGGER fail_screenshot_import")

        try upgraded.importScreenshotPerson(update, ownerID: scope.ownerID, at: now)
        let newPerson = try XCTUnwrap(upgraded.people(ownerID: scope.ownerID).first(where: { $0.id == update.personID }))
        try upgraded.removePerson(newPerson)
        let reopened = try LocalPreferenceStore(url: url, key: key)
        try reopened.importScreenshotPerson(update, ownerID: scope.ownerID, at: now)
        XCTAssertEqual(try reopened.people(ownerID: scope.ownerID).map(\.id), [current.id])
        try reopened.purgeExpired(at: update.expiresAt)
        XCTAssertEqual(try scalar("SELECT count(*) FROM screenshot_import_receipt"), 0)
        XCTAssertThrowsError(try reopened.importScreenshotPerson(update, ownerID: scope.ownerID, at: update.expiresAt))
    }

    func testConflictMigrationFromVersionTwoPreservesPreferencesAndGoals() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        _ = try store.savePreference("Synthetic v2 preference", evidenceNote: "Synthetic preference source",
                                     for: consent, until: end, at: now)
        let goal = try store.saveCommunicationGoal("Synthetic v2 goal", evidenceNote: "Synthetic goal source",
                                                   for: consent, until: end, at: now)
        let previousPreferences = try store.withPreferenceExport(for: consent, clock: { now }) { $0 }
        let previousGoals = try store.withCommunicationGoalExport(for: consent, clock: { now }) { $0 }
        try execute("DROP TABLE screenshot_import_receipt; DROP TABLE person_memory; DROP TABLE local_person; DROP TABLE preference_conflict; PRAGMA user_version = 2")
        XCTAssertThrowsError(try LocalPreferenceStore(url: url, key: SymmetricKey(size: .bits256)))
        XCTAssertEqual(try scalar("PRAGMA user_version"), 2)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM sqlite_schema WHERE name = 'preference_conflict'"), 0)

        let migrated = try LocalPreferenceStore(url: url, key: key)
        XCTAssertEqual(try scalar("PRAGMA user_version"), 5)
        XCTAssertEqual(try migrated.withPreferenceExport(for: consent, clock: { now }) { $0 }, previousPreferences)
        XCTAssertEqual(try migrated.withCommunicationGoalExport(for: consent, clock: { now }) { $0 }, previousGoals)
        XCTAssertEqual(try migrated.communicationGoals(for: consent, at: now).map(\.id), [goal])
        XCTAssertTrue(try migrated.preferenceConflicts(for: consent, at: now).isEmpty)
    }

    func testGoalMigrationAuthenticatesBeforeUpgradingAndPreservesLegacyPreferenceExport() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        _ = try store.savePreference("Synthetic v1 preference", evidenceNote: "Synthetic v1 source",
                                     for: consent, until: end, at: now)
        let before = try store.withPreferenceExport(for: consent, clock: { now }) { $0 }
        let evidence = try textValue("SELECT hex(payload) FROM evidence")
        let preference = try textValue("SELECT hex(payload) FROM preference")
        try execute("DROP TABLE screenshot_import_receipt; DROP TABLE person_memory; DROP TABLE local_person; DROP TABLE preference_conflict; DROP TABLE communication_goal; PRAGMA user_version = 1")

        XCTAssertThrowsError(try LocalPreferenceStore(url: url, key: SymmetricKey(size: .bits256)))
        XCTAssertEqual(try scalar("PRAGMA user_version"), 1)
        XCTAssertEqual(try scalar("SELECT count(*) FROM sqlite_schema WHERE name = 'communication_goal'"), 0)

        try execute("CREATE TABLE communication_goal (synthetic_conflict INTEGER);")
        XCTAssertThrowsError(try LocalPreferenceStore(url: url, key: key))
        XCTAssertEqual(try scalar("PRAGMA user_version"), 1)
        try execute("DROP TABLE communication_goal")

        let migrated = try LocalPreferenceStore(url: url, key: key)
        XCTAssertEqual(try scalar("PRAGMA user_version"), 5)
        XCTAssertEqual(try textValue("SELECT hex(payload) FROM evidence"), evidence)
        XCTAssertEqual(try textValue("SELECT hex(payload) FROM preference"), preference)
        XCTAssertEqual(try migrated.withPreferenceExport(for: consent, clock: { now }) { $0 }, before)
    }

    func testCommunicationGoalsRemainScopedAndIndependentFromPreferenceSearchAndExport() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let other = try store.optIn(for: PreferenceScope(ownerID: scope.ownerID, conversationID: UUID()), until: end, at: now)
        let otherOwner = try store.optIn(for: PreferenceScope(ownerID: UUID(), conversationID: scope.conversationID), until: end, at: now)
        let pref = try store.savePreference("Synthetic preference", evidenceNote: "Synthetic preference source",
                                           for: consent, until: end, at: now)
        let export = try store.withPreferenceExport(for: consent, clock: { now }) { $0 }
        let id = try store.saveCommunicationGoal("Synthetic goal", evidenceNote: "Synthetic goal source",
                                                 for: consent, until: end, at: now)
        let reopened = try LocalPreferenceStore(url: url, key: key)
        let initial = try XCTUnwrap(reopened.communicationGoals(for: consent, at: now).first)
        XCTAssertEqual(initial.id, id)
        XCTAssertEqual(initial.scope, scope)
        XCTAssertEqual(initial.value, "Synthetic goal")
        XCTAssertEqual(initial.source, .userDeclared)
        XCTAssertEqual(initial.evidenceRecordedAt, now)
        XCTAssertEqual(initial.evidenceNote, "Synthetic goal source")
        for otherConsent in [other, otherOwner] {
            XCTAssertTrue(try reopened.communicationGoals(for: otherConsent, at: now).isEmpty)
            XCTAssertThrowsError(try reopened.correctCommunicationGoal(id, expectedEvidenceID: initial.evidenceID, value: "Synthetic wrong goal",
                                                                        evidenceNote: "Synthetic wrong source",
                                                                        for: otherConsent, at: now))
            XCTAssertThrowsError(try reopened.deleteCommunicationGoal(id, expectedEvidenceID: initial.evidenceID,
                                                                       for: otherConsent, at: now))
        }
        XCTAssertTrue(try reopened.retrievePreferences(matching: "Synthetic goal", for: consent, at: now).isEmpty)
        XCTAssertEqual(try reopened.withPreferenceExport(for: consent, clock: { now }) { $0 }, export)
        XCTAssertThrowsError(try reopened.correctCommunicationGoal(.init(rawValue: pref), expectedEvidenceID: initial.evidenceID,
                                                                    value: "Synthetic wrong kind",
                                                                    evidenceNote: "Synthetic wrong source", for: consent, at: now))
        XCTAssertThrowsError(try reopened.correctPreference(id.rawValue, value: "Synthetic wrong kind", for: consent, at: now))
        let later = now.addingTimeInterval(1)
        try reopened.correctCommunicationGoal(id, expectedEvidenceID: initial.evidenceID,
                                               value: "Synthetic revised goal", evidenceNote: "Synthetic revised source",
                                               for: consent, at: later)
        let edited = try XCTUnwrap(reopened.communicationGoals(for: consent, at: later).first)
        XCTAssertEqual(edited.id, id)
        XCTAssertEqual(edited.value, "Synthetic revised goal")
        XCTAssertEqual(edited.evidenceNote, "Synthetic revised source")
        XCTAssertEqual(edited.evidenceRecordedAt, later)
        XCTAssertNotEqual(edited.evidenceID, initial.evidenceID)
        XCTAssertEqual(edited.expiresAt, end)
        XCTAssertTrue(try reopened.communicationGoals(for: consent, at: now).isEmpty)
        XCTAssertThrowsError(try reopened.correctCommunicationGoal(id, expectedEvidenceID: edited.evidenceID,
                                                                    value: "Synthetic backdated goal",
                                                                    evidenceNote: "Synthetic backdated source", for: consent, at: now))
        try reopened.deleteCommunicationGoal(id, expectedEvidenceID: edited.evidenceID, for: consent, at: later)
        let openedAgain = try LocalPreferenceStore(url: url, key: key)
        XCTAssertTrue(try openedAgain.communicationGoals(for: consent, at: later).isEmpty)
        XCTAssertEqual(try openedAgain.preferences(for: consent, at: later).map(\.id), [pref])
    }

    func testCommunicationGoalSearchMatchesOnlyCurrentScopedGoalsAndEvidence() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let otherScopes = [PreferenceScope(ownerID: scope.ownerID, conversationID: UUID()),
                           PreferenceScope(ownerID: UUID(), conversationID: scope.conversationID)]
        for otherScope in otherScopes {
            let otherConsent = try store.optIn(for: otherScope, until: end, at: now)
            _ = try store.saveCommunicationGoal("Synthetic resume target in other scope", evidenceNote: "Synthetic source",
                                                for: otherConsent, until: end, at: now)
        }
        _ = try store.savePreference("Synthetic resume preference", evidenceNote: "Synthetic source",
                                     for: consent, until: end, at: now)
        _ = try store.saveCommunicationGoal("Synthetic résumé expired", evidenceNote: "Synthetic source",
                                            for: consent, until: now.addingTimeInterval(1), at: now)
        let older = try store.saveCommunicationGoal("Synthetic follow-up", evidenceNote: "Synthetic résumé evidence",
                                                    for: consent, until: end, at: now)
        let later = now.addingTimeInterval(2)
        let newer = try store.saveCommunicationGoal("Synthetic résumé wording", evidenceNote: "Synthetic résumé reference",
                                                    for: consent, until: end, at: later)
        let reopened = try LocalPreferenceStore(url: url, key: key)
        let matches = try reopened.retrieveCommunicationGoals(matching: " ＲＥＳＵＭＥ ", for: consent, at: later)
        XCTAssertEqual(matches.map(\.goal.id), [newer, older])
        XCTAssertEqual(matches.map(\.field), [.goal, .evidence])
        XCTAssertEqual(matches.map(\.goal.scope), [scope, scope])
        XCTAssertEqual(matches.map(\.goal.source), [.userDeclared, .userDeclared])
        XCTAssertEqual(matches.last?.goal.evidenceRecordedAt, now)
        XCTAssertEqual(matches.last?.goal.expiresAt, end)

        let original = try XCTUnwrap(matches.last?.goal)
        let correctedAt = later.addingTimeInterval(1)
        try reopened.correctCommunicationGoal(older, expectedEvidenceID: original.evidenceID, value: original.value,
                                               evidenceNote: "Synthetic revised evidence", for: consent, at: correctedAt)
        XCTAssertEqual(try reopened.retrieveCommunicationGoals(matching: "resume", for: consent, at: correctedAt)
            .map(\.goal.id), [newer])
        let revised = try XCTUnwrap(reopened.retrieveCommunicationGoals(matching: "revised", for: consent, at: correctedAt).first)
        XCTAssertNotEqual(revised.goal.evidenceID, original.evidenceID)
        try reopened.deleteCommunicationGoal(older, expectedEvidenceID: revised.goal.evidenceID, for: consent, at: correctedAt)
        XCTAssertTrue(try reopened.retrieveCommunicationGoals(matching: "revised", for: consent, at: correctedAt).isEmpty)
        XCTAssertThrowsError(try reopened.retrieveCommunicationGoals(matching: "resume", for: consent, at: end)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .inactiveConsent)
        }
        try reopened.revoke(consent)
        let renewed = try reopened.optIn(for: scope, until: end, at: correctedAt)
        XCTAssertThrowsError(try store.retrieveCommunicationGoals(matching: "resume", for: consent, at: correctedAt)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .inactiveConsent)
        }
        XCTAssertTrue(try store.retrieveCommunicationGoals(matching: "resume", for: renewed, at: correctedAt).isEmpty)
    }

    func testCommunicationGoalSearchBoundsVerifiedMatchesAndRejectsInvalidQueries() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let older = try store.saveCommunicationGoal("Synthetic boundary old", evidenceNote: "Synthetic source",
                                                    for: consent, until: end, at: now)
        let later = now.addingTimeInterval(1)
        let newer = try store.saveCommunicationGoal("Synthetic boundary new", evidenceNote: "Synthetic source",
                                                    for: consent, until: end, at: later)
        let asOf = later.addingTimeInterval(1)
        _ = try store.saveCommunicationGoal("Synthetic unrelated current goal", evidenceNote: "Synthetic source",
                                            for: consent, until: end, at: asOf)
        try execute("UPDATE communication_goal SET payload = zeroblob(28) WHERE id = '\(older.rawValue.uuidString)'")
        XCTAssertEqual(try store.retrieveCommunicationGoals(matching: "boundary", for: consent, at: asOf, limit: 1)
            .map(\.goal.id), [newer])
        XCTAssertThrowsError(try store.retrieveCommunicationGoals(matching: "boundary", for: consent, at: asOf, limit: 2)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .unreadable)
        }
        for (query, limit) in [(" ", 1), (String(repeating: "x", count: 8_193), 1), ("boundary", 0), ("boundary", 101)] {
            XCTAssertThrowsError(try store.retrieveCommunicationGoals(matching: query, for: consent, at: asOf, limit: limit)) {
                XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .invalidInput)
            }
        }
    }

    func testCommunicationGoalCiphertextCannotCrossKindContactOrExpiry() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let first = try store.optIn(for: scope, until: end, at: now)
        let second = try store.optIn(for: PreferenceScope(ownerID: scope.ownerID, conversationID: UUID()), until: end, at: now)
        let goal = try store.saveCommunicationGoal("Synthetic goal plaintext", evidenceNote: "Synthetic rationale plaintext",
                                                   for: first, until: end, at: now)
        let other = try store.saveCommunicationGoal("Synthetic other goal", evidenceNote: "Synthetic other reason",
                                                    for: second, until: end, at: now)
        _ = try store.savePreference("Synthetic preference", evidenceNote: "Synthetic source", for: first, until: end, at: now)
        let file = try Data(contentsOf: url)
        XCTAssertNil(file.range(of: Data("Synthetic goal plaintext".utf8)))
        XCTAssertNil(file.range(of: Data("Synthetic rationale plaintext".utf8)))

        let firstID = goal.rawValue.uuidString
        let secondID = other.rawValue.uuidString
        try execute("""
            UPDATE communication_goal SET payload = (SELECT payload FROM communication_goal WHERE id = '\(firstID)')
            WHERE id = '\(secondID)'
            """)
        XCTAssertThrowsError(try store.communicationGoals(for: second, at: now))
        try execute("UPDATE communication_goal SET expires_at = expires_at + 1 WHERE id = '\(firstID)'")
        XCTAssertThrowsError(try store.communicationGoals(for: first, at: now))
        try execute("""
            UPDATE communication_goal SET expires_at = expires_at - 1, payload = (SELECT payload FROM preference)
            WHERE id = '\(firstID)'
            """)
        XCTAssertThrowsError(try store.communicationGoals(for: first, at: now))
        XCTAssertEqual(try store.preferences(for: first, at: now).map(\.value), ["Synthetic preference"])
    }

    func testStaleCommunicationGoalEditorCannotOverwriteOrDeleteNewerEvidence() throws {
        let first = try LocalPreferenceStore(url: url, key: key)
        let second = try LocalPreferenceStore(url: url, key: key)
        let consent = try first.optIn(for: scope, until: end, at: now)
        let id = try first.saveCommunicationGoal("Synthetic original goal", evidenceNote: "Synthetic original source",
                                                 for: consent, until: end, at: now)
        let stale = try XCTUnwrap(first.communicationGoals(for: consent, at: now).first)
        let later = now.addingTimeInterval(1)
        try second.correctCommunicationGoal(id, expectedEvidenceID: stale.evidenceID,
                                             value: "Synthetic current goal", evidenceNote: "Synthetic current source",
                                             for: consent, at: later)
        let current = try XCTUnwrap(second.communicationGoals(for: consent, at: later).first)
        XCTAssertNotEqual(stale.evidenceID, current.evidenceID)
        XCTAssertThrowsError(try first.correctCommunicationGoal(stale.id, expectedEvidenceID: stale.evidenceID,
                                                                 value: "Synthetic obsolete goal",
                                                                 evidenceNote: "Synthetic obsolete source", for: consent, at: later)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .staleGoal)
        }
        XCTAssertEqual(try second.communicationGoals(for: consent, at: later).map(\.value), [current.value])
        XCTAssertThrowsError(try first.deleteCommunicationGoal(stale.id, expectedEvidenceID: stale.evidenceID,
                                                                for: consent, at: later)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .staleGoal)
        }
        XCTAssertEqual(try second.communicationGoals(for: consent, at: later).map(\.evidenceID), [current.evidenceID])
    }

    func testSavedGoalResolutionAuthenticatesExactScopeConsentAndEvidenceRevision() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let otherScope = PreferenceScope(ownerID: scope.ownerID, conversationID: UUID())
        let other = try store.optIn(for: otherScope, until: end, at: now)
        let later = now.addingTimeInterval(1)
        let goalExpiry = now.addingTimeInterval(3)
        let id = try store.saveCommunicationGoal("Synthetic practice goal", evidenceNote: "Synthetic first evidence",
                                                 for: consent, until: goalExpiry, at: now)
        let original = try XCTUnwrap(store.communicationGoals(for: consent, at: now).first)
        let resolved = try store.communicationGoal(id, expectedEvidenceID: original.evidenceID, for: consent, at: now)
        XCTAssertEqual(resolved.value, "Synthetic practice goal")
        XCTAssertEqual(resolved.scope, scope)
        XCTAssertThrowsError(try store.communicationGoal(id, expectedEvidenceID: original.evidenceID, for: other, at: now)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .missingGoal)
        }

        try store.correctCommunicationGoal(id, expectedEvidenceID: original.evidenceID,
                                          value: original.value, evidenceNote: "Synthetic replacement evidence", for: consent, at: later)
        XCTAssertThrowsError(try store.communicationGoal(id, expectedEvidenceID: original.evidenceID, for: consent, at: later)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .staleGoal)
        }
        let edited = try XCTUnwrap(store.communicationGoals(for: consent, at: later).first)
        XCTAssertEqual(try store.communicationGoal(id, expectedEvidenceID: edited.evidenceID, for: consent, at: later).value, original.value)
        XCTAssertThrowsError(try store.communicationGoal(id, expectedEvidenceID: edited.evidenceID, for: consent, at: goalExpiry)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .missingGoal)
        }
        try store.deleteCommunicationGoal(id, expectedEvidenceID: edited.evidenceID, for: consent, at: later)
        XCTAssertThrowsError(try store.communicationGoal(id, expectedEvidenceID: edited.evidenceID, for: consent, at: later)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .missingGoal)
        }
        try store.revoke(consent)
        let renewed = try store.optIn(for: scope, until: end, at: later)
        XCTAssertNotEqual(renewed, consent)
        XCTAssertThrowsError(try store.communicationGoal(id, expectedEvidenceID: edited.evidenceID, for: consent, at: later)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .inactiveConsent)
        }
    }

    func testRecentGoalSelectionIsBoundedAndStaysInTheCurrentConversation() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let otherScope = PreferenceScope(ownerID: scope.ownerID, conversationID: UUID())
        let other = try store.optIn(for: otherScope, until: end, at: now)
        let previewAt = now.addingTimeInterval(30)
        let inserted = try (0..<24).map { index in
            try store.saveCommunicationGoal("Synthetic goal \(index)", evidenceNote: "Synthetic declared evidence",
                                             for: consent, until: end, at: now.addingTimeInterval(Double(index)))
        }
        _ = try store.saveCommunicationGoal("Synthetic neighboring scope", evidenceNote: "Synthetic declared evidence",
                                           for: other, until: end, at: previewAt)
        _ = try store.saveCommunicationGoal("Synthetic expired goal", evidenceNote: "Synthetic declared evidence",
                                           for: consent, until: previewAt, at: now.addingTimeInterval(25))

        let recent = try store.recentCommunicationGoals(for: consent, at: previewAt)
        XCTAssertEqual(recent.map(\.id), Array(inserted.suffix(20).reversed()))
        try store.revoke(consent)
        XCTAssertThrowsError(try store.recentCommunicationGoals(for: consent, at: previewAt)) {
            XCTAssertEqual($0 as? LocalPreferenceStore.StoreError, .inactiveConsent)
        }
    }

    func testCommunicationGoalsRequireCurrentConsentAndPurgeOnExpiryOrRevocation() throws {
        let store = try LocalPreferenceStore(url: url, key: key)
        let consent = try store.optIn(for: scope, until: end, at: now)
        let shortExpiry = now.addingTimeInterval(5)
        _ = try store.saveCommunicationGoal("Synthetic expiring goal", evidenceNote: "Synthetic explicit source",
                                             for: consent, until: shortExpiry, at: now)
        XCTAssertTrue(try store.communicationGoals(for: consent, at: shortExpiry).isEmpty)
        try store.purgeExpired(at: shortExpiry)
        XCTAssertEqual(try scalar("SELECT count(*) FROM communication_goal"), 0)
        _ = try store.saveCommunicationGoal("Synthetic retained goal", evidenceNote: "Synthetic explicit source",
                                             for: consent, until: end, at: shortExpiry)
        try store.revoke(consent)
        XCTAssertEqual(try scalar("SELECT count(*) FROM communication_goal"), 0)
        let renewed = try store.optIn(for: scope, until: end, at: shortExpiry)
        XCTAssertThrowsError(try store.communicationGoals(for: consent, at: shortExpiry))
        XCTAssertThrowsError(try store.saveCommunicationGoal("Synthetic unauthorized", evidenceNote: "Synthetic source",
                                                              for: consent, until: end, at: shortExpiry))
        XCTAssertTrue(try store.communicationGoals(for: renewed, at: shortExpiry).isEmpty)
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

    private func textValue(_ sql: String) throws -> String {
        try withDatabase { db in
            var statement: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
            return String(cString: try XCTUnwrap(sqlite3_column_text(statement, 0)))
        }
    }

    private func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        return try body(XCTUnwrap(db))
    }
}
