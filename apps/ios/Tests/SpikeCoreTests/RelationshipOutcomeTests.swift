import Foundation
import XCTest
@testable import SpikeCore

final class RelationshipOutcomeTests: XCTestCase {
    private typealias Outcome = RelationshipOutcome
    private let scope = PreferenceScope(ownerID: UUID(), conversationID: UUID())
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let goal = "Agree on a synthetic practice time."

    func testSavedGoalCanBeUsedOnlyWithinTheReviewByteLimit() {
        let boundary = String(repeating: "界", count: 2_666) + "ab"
        XCTAssertEqual(boundary.utf8.count, 8_000)
        XCTAssertTrue(Outcome.canEvaluate(goal: boundary))
        XCTAssertFalse(Outcome.canEvaluate(goal: boundary + "c"))
        XCTAssertFalse(Outcome.canEvaluate(goal: "  "))
    }

    func testSelectedDraftAndMissingOrUnlinkedReplyCannotBeLearned() {
        let outgoing = message(.outgoing, offset: -30)
        let unlinked = message(.incoming, offset: -20)
        XCTAssertEqual(review(outgoing: nil, replies: [unlinked]), .unknown(.outgoingNotObserved))
        XCTAssertEqual(review(outgoing: outgoing, replies: []), .unknown(.noReply))
        XCTAssertEqual(review(outgoing: outgoing, replies: [unlinked]), .unknown(.noReply))
    }

    func testWrongOwnerOrContactCannotSupplyAnObservedReply() {
        let outgoing = message(.outgoing, offset: -30)
        let otherContact = PreferenceScope(ownerID: scope.ownerID, conversationID: UUID())
        let otherOwner = PreferenceScope(ownerID: UUID(), conversationID: scope.conversationID)
        let foreignReplies = [otherContact, otherOwner].map { foreign in
            message(.incoming, offset: -20, scopedTo: foreign, replyingTo: outgoing.id)
        }
        XCTAssertEqual(review(outgoing: outgoing, replies: foreignReplies), .unknown(.noReply))
        XCTAssertEqual(
            review(outgoing: message(.outgoing, offset: -30, scopedTo: otherOwner), replies: []),
            .unknown(.outgoingNotObserved)
        )
    }

    func testOneObservedSameContactReplyBecomesARecordOnlyAfterConfirmation() throws {
        let outbound = message(.outgoing, offset: -30)
        let reply = message(.incoming, offset: -20, replyingTo: outbound.id)
        let authorization = consent()
        let pending = try XCTUnwrap(pending(from: review(outgoing: outbound, replies: [reply, reply], consent: authorization)))
        XCTAssertEqual(pending.goal, goal)
        XCTAssertEqual(pending.scope, scope)
        XCTAssertEqual(pending.outgoing, outbound)
        XCTAssertEqual(pending.reply, reply)
        let record = try XCTUnwrap(Outcome.confirm(
            pending, as: .achieved, outgoing: outbound, replies: [reply], consent: authorization, at: now
        ))
        XCTAssertEqual(record.outcome, .achieved)
        XCTAssertEqual(record.goal, goal)
        XCTAssertEqual(record.scope, scope)
        XCTAssertEqual(record.outgoing, outbound)
        XCTAssertEqual(record.reply, reply)
        XCTAssertEqual(record.confirmedAt, now)
        XCTAssertEqual(record.limitation, .observationOnly)
    }

    func testDistinctOrConflictingIdentitiesDoNotProduceAReview() {
        let outbound = message(.outgoing, offset: -30)
        let reply = message(.incoming, offset: -20, replyingTo: outbound.id)
        let differentReply = message(.incoming, offset: -15, replyingTo: outbound.id)
        let sameIDUnlinked = message(.incoming, offset: -20, id: reply.id)
        let sameAsOutgoing = message(.incoming, offset: -20, id: outbound.id, replyingTo: outbound.id)
        for observations in [[reply, differentReply], [reply, sameIDUnlinked], [sameAsOutgoing]] {
            XCTAssertEqual(review(outgoing: outbound, replies: observations), .unknown(.conflictingEvidence))
        }
    }

    func testCaptureTimeDoesNotProveMessageOrderAndFutureEvidenceIsRejected() {
        let outbound = message(.outgoing, offset: -30)
        let invalidReplies = [
            message(.incoming, offset: -31, replyingTo: outbound.id),
            message(.incoming, offset: -30, replyingTo: outbound.id),
            message(.incoming, offset: 1, replyingTo: outbound.id)
        ]
        for reply in invalidReplies {
            XCTAssertEqual(review(outgoing: outbound, replies: [reply]), .unknown(.conflictingEvidence))
        }
    }

    func testSameFrameOrdinalCanEstablishOrderOnlyAtTheSameRevision() throws {
        let segment = UUID()
        let authorization = consent()
        let outbound = message(.outgoing, position: .segment(id: segment, version: 3, order: 4))
        let reply = message(.incoming, position: .segment(id: segment, version: 3, order: 5), replyingTo: outbound.id)
        let prepared = try XCTUnwrap(pending(from: review(outgoing: outbound, replies: [reply], consent: authorization)))
        let corrected = message(
            .incoming, id: reply.id, position: .segment(id: segment, version: 4, order: 5), replyingTo: outbound.id
        )
        let otherSegment = message(.incoming, position: .segment(id: UUID(), version: 3, order: 5), replyingTo: outbound.id)
        for ambiguous in [corrected, otherSegment] {
            XCTAssertEqual(review(outgoing: outbound, replies: [ambiguous]), .unknown(.conflictingEvidence))
            XCTAssertNil(Outcome.confirm(
                prepared, as: .ambiguous, outgoing: outbound, replies: [ambiguous], consent: authorization, at: now
            ))
        }
        let revisedOutbound = message(.outgoing, id: outbound.id, position: .segment(id: segment, version: 4, order: 4))
        XCTAssertNil(Outcome.confirm(
            prepared, as: .ambiguous, outgoing: revisedOutbound, replies: [corrected], consent: authorization, at: now
        ))
    }

    func testConfirmationRechecksScopeAndAuthorizationIdentityAndExpiry() throws {
        let outbound = message(.outgoing, offset: -30)
        let reply = message(.incoming, offset: -20, replyingTo: outbound.id)
        let authorization = consent()
        let prepared = try XCTUnwrap(pending(from: review(outgoing: outbound, replies: [reply], consent: authorization)))
        for replacement in [nil, consent(), consent(scopedTo: PreferenceScope(ownerID: scope.ownerID, conversationID: UUID()))] {
            XCTAssertNil(Outcome.confirm(
                prepared, as: .notAchieved, outgoing: outbound, replies: [reply], consent: replacement, at: now
            ))
        }
        XCTAssertNil(Outcome.confirm(
            prepared, as: .notAchieved, outgoing: outbound, replies: [reply], consent: authorization, at: authorization.expiresAt
        ))
        XCTAssertNil(Outcome.confirm(
            prepared, as: .notAchieved, outgoing: outbound, replies: [], consent: authorization, at: now
        ))
        XCTAssertNil(Outcome.confirm(
            prepared, as: .notAchieved, outgoing: outbound, replies: [reply], consent: authorization,
            at: now.addingTimeInterval(-0.5)
        ))
    }

    private func message(
        _ direction: Outcome.Direction, offset: TimeInterval = 0, id: UUID = UUID(),
        scopedTo scope: PreferenceScope? = nil, position: Outcome.Position? = nil, replyingTo: UUID? = nil
    ) -> Outcome.Observation {
        let time = now.addingTimeInterval(offset)
        return .init(
            id: id, scope: scope ?? self.scope, direction: direction, observedAt: time,
            position: position ?? .messageTime(time), replyingTo: replyingTo
        )
    }

    private func consent(scopedTo scope: PreferenceScope? = nil) -> Outcome.ReviewConsent {
        .init(scope: scope ?? self.scope, grantedAt: now.addingTimeInterval(-1), expiresAt: now.addingTimeInterval(60))
    }

    private func review(
        outgoing: Outcome.Observation?, replies: [Outcome.Observation], consent authorization: Outcome.ReviewConsent? = nil
    ) -> Outcome.Review {
        Outcome.evaluate(scope: scope, goal: goal, outgoing: outgoing, replies: replies, consent: authorization ?? consent(), at: now)
    }

    private func pending(from review: Outcome.Review) -> Outcome.Pending? {
        if case let .needsConfirmation(pending) = review { return pending }
        return nil
    }
}
