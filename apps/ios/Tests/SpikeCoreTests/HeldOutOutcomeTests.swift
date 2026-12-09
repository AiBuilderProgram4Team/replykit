import Foundation
import XCTest
@testable import SpikeCore

final class HeldOutOutcomeTests: XCTestCase {
    private typealias Outcome = RelationshipOutcome
    private typealias Observation = Outcome.Observation

    private let now = Date(timeIntervalSince1970: 1_767_225_600)
    private let goal = "Agree on the synthetic practice time."
    private let scope = PreferenceScope(ownerID: HeldOutOutcomeTests.identifier(1), conversationID: HeldOutOutcomeTests.identifier(2))
    private let outgoingID = HeldOutOutcomeTests.identifier(3)
    private let replyID = HeldOutOutcomeTests.identifier(4)

    func testInsufficientEvidenceCannotProduceAnOutcome() {
        let sent = outgoing()
        let received = reply()
        let otherOwner = PreferenceScope(ownerID: Self.identifier(6), conversationID: scope.conversationID)
        let otherConversation = PreferenceScope(ownerID: scope.ownerID, conversationID: Self.identifier(7))
        let cases: [(name: String, outgoing: Observation?, replies: [Observation], consent: Outcome.ReviewConsent?, reason: Outcome.Reason?)] = [
            ("no observed send", nil, [received], consent, .outgoingNotObserved),
            ("no visible reply", sent, [], consent, .noReply),
            ("same instant", sent, [reply(messageOffset: -50)], consent, nil),
            ("older reply", sent, [reply(messageOffset: -51)], consent, nil),
            ("different owner", sent, [reply(scope: otherOwner)], consent, nil),
            ("different conversation", sent, [reply(scope: otherConversation)], consent, nil),
            ("reply to another outgoing", sent, [reply(replyingTo: Self.identifier(8))], consent, nil),
            ("conflicting evidence", sent, [received, reply(messageOffset: -29)], consent, nil),
            ("consent revoked", sent, [received], nil, .inactiveConsent),
            ("future reply", sent, [reply(messageOffset: 3, observationOffset: 4)], consent, nil)
        ]
        guard case .needsConfirmation(let control) = evaluate(outgoing: sent, replies: [received], consent: consent) else {
            return XCTFail("The valid control pair could not be reviewed.")
        }

        for test in cases {
            guard case .unknown(let reason) = evaluate(outgoing: test.outgoing, replies: test.replies, consent: test.consent) else {
                XCTFail("Unexpected usable pair in \(test.name).")
                continue
            }
            if let expected = test.reason {
                XCTAssertEqual(reason, expected, test.name)
            }
            XCTAssertNil(Outcome.confirm(
                control, as: .achieved, outgoing: test.outgoing, replies: test.replies, consent: test.consent, at: now
            ), test.name)
        }
    }

    func testValidPairStillNeedsAnExplicitHumanOutcome() {
        let sent = outgoing()
        let received = reply()
        guard case .needsConfirmation(let pending) = evaluate(outgoing: sent, replies: [received], consent: consent) else {
            return XCTFail("Matching observations should await confirmation.")
        }
        XCTAssertEqual(pending.scope, scope)
        XCTAssertEqual(pending.goal, goal)
        XCTAssertEqual(pending.outgoing, sent)
        XCTAssertEqual(pending.reply, received)
    }

    func testConfirmedOutcomePreservesGoalScopeAndBothObservations() {
        let sent = outgoing()
        let received = reply()
        guard case .needsConfirmation(let pending) = evaluate(outgoing: sent, replies: [received], consent: consent) else {
            return XCTFail("Matching observations should await confirmation.")
        }
        let classifications: [Outcome.GoalOutcome] = [.achieved, .notAchieved, .ambiguous]
        for classification in classifications {
            guard let record = Outcome.confirm(
                pending, as: classification, outgoing: sent, replies: [received], consent: consent, at: now
            ) else {
                XCTFail("A valid pair did not accept its human classification.")
                continue
            }
            XCTAssertEqual(record.scope, scope)
            XCTAssertEqual(record.goal, goal)
            XCTAssertEqual(record.outgoing, sent)
            XCTAssertEqual(record.reply, received)
            XCTAssertEqual(record.outcome, classification)
            XCTAssertEqual(record.confirmedAt, now)
            XCTAssertEqual(record.limitation, .observationOnly)
        }
    }

    private var consent: Outcome.ReviewConsent {
        Outcome.ReviewConsent(
            scope: scope, id: Self.identifier(5), grantedAt: now.addingTimeInterval(-15), expiresAt: now.addingTimeInterval(60)
        )
    }

    private func outgoing() -> Observation {
        Observation(
            id: outgoingID, scope: scope, direction: .outgoing, observedAt: now.addingTimeInterval(-12),
            position: .messageTime(now.addingTimeInterval(-50))
        )
    }

    private func reply(
        scope otherScope: PreferenceScope? = nil, replyingTo otherOutgoing: UUID? = nil,
        messageOffset: TimeInterval = -30, observationOffset: TimeInterval = -9
    ) -> Observation {
        Observation(
            id: replyID, scope: otherScope ?? scope, direction: .incoming, observedAt: now.addingTimeInterval(observationOffset),
            position: .messageTime(now.addingTimeInterval(messageOffset)), replyingTo: otherOutgoing ?? outgoingID
        )
    }

    private func evaluate(outgoing: Observation?, replies: [Observation], consent: Outcome.ReviewConsent?) -> Outcome.Review {
        Outcome.evaluate(scope: scope, goal: goal, outgoing: outgoing, replies: replies, consent: consent, at: now)
    }

    private static func identifier(_ index: UInt8) -> UUID {
        UUID(uuid: (16, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, index))
    }
}
