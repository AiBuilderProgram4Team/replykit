import Foundation
import XCTest
@testable import SpikeCore

final class LiveCaptureGateTests: XCTestCase {
    private enum TestFailure: Error { case expectedGrantRequest, expectedCapture }

    private let now = ContinuousClock.now
    private let scope = LiveCaptureGate.Scope(
        conversationID: UUID(), sourceID: UUID(), regionID: UUID(), purpose: .draftReview
    )

    func testIdleRequiresFreshUserStartAndMatchingVisibleOSGrant() throws {
        var gate = LiveCaptureGate()
        XCTAssertEqual(gate.state, .idle)
        let session = try begin(&gate, limit: .fiveMinutes)
        XCTAssertEqual(gate.apply(.sourceChanged(session.id, .confirmed(scope, .visible)), at: now), .none)
        XCTAssertEqual(gate.state, .awaitingGrant(session))

        let token = try confirm(&gate, session: session)
        XCTAssertEqual(gate.state, .capturing(session, token))
        XCTAssertEqual(gate.apply(.work(token, .confirmed(scope, .visible)), at: now), .acceptWork)
        XCTAssertEqual(LiveCaptureGate().state, .idle)
    }

    func testEveryDurationKeepsItsDeadlineThroughGrantAndPause() throws {
        let durations: [(LiveCaptureGate.TimeLimit, Duration)] = [
            (.fiveMinutes, .seconds(300)), (.fifteenMinutes, .seconds(900)), (.thirtyMinutes, .seconds(1_800))
        ]
        for (limit, duration) in durations {
            var gate = LiveCaptureGate()
            let session = try begin(&gate, limit: limit)
            XCTAssertEqual(session.deadline, now.advanced(by: duration))
            let delayedGrant = now.advanced(by: .seconds(1))
            let old = try confirm(&gate, session: session, at: delayedGrant)
            let pausedAt = now.advanced(by: .seconds(2))
            XCTAssertEqual(gate.apply(.pause(session.id), at: pausedAt), .cancelCaptureAndWork(session.id))
            XCTAssertEqual(gate.state, .paused(session))
            XCTAssertEqual(gate.apply(.work(old, .confirmed(scope, .visible)), at: pausedAt), .none)
            XCTAssertEqual(gate.apply(.sourceChanged(session.id, .confirmed(scope, .visible)), at: pausedAt), .none)
            XCTAssertEqual(gate.state, .paused(session))
            XCTAssertEqual(gate.apply(.resume(session.id, .confirmed(scope, .notVisible)), at: pausedAt), .none)

            let beforeExpiry = session.deadline.advanced(by: .milliseconds(-1))
            guard case let .captureAuthorized(new) = gate.apply(.resume(session.id, .confirmed(scope, .visible)),
                                                               at: beforeExpiry) else {
                return XCTFail("The session should resume before its original deadline.")
            }
            XCTAssertNotEqual(old, new)
            XCTAssertEqual(gate.state, .capturing(session, new))
            XCTAssertEqual(gate.apply(.work(old, .confirmed(scope, .visible)), at: beforeExpiry), .none)
            XCTAssertEqual(gate.apply(.work(new, .confirmed(scope, .visible)), at: beforeExpiry), .acceptWork)
            XCTAssertEqual(gate.apply(.work(new, .confirmed(scope, .visible)), at: session.deadline),
                           .cancelAndPurge(session.id, .expired))
            XCTAssertEqual(gate.apply(.work(new, .confirmed(scope, .visible)), at: session.deadline), .none)
        }
    }

    func testMissingIndicatorUnsupportedAndWrongRegionNeverAuthorizeCapture() throws {
        let otherRegion = LiveCaptureGate.Scope(
            conversationID: scope.conversationID, sourceID: scope.sourceID, regionID: UUID(), purpose: scope.purpose
        )
        let cases: [(LiveCaptureGate.SourceStatus, LiveCaptureGate.EndReason)] = [
            (.confirmed(scope, .notVisible), .indicatorUnavailable),
            (.unsupported, .unsupported),
            (.confirmed(otherRegion, .visible), .sourceChanged)
        ]
        for (status, reason) in cases {
            var gate = LiveCaptureGate()
            let session = try begin(&gate, limit: .fiveMinutes)
            XCTAssertEqual(gate.apply(.confirmStart(session.id, status), at: now), .cancelAndPurge(session.id, reason))
            XCTAssertEqual(gate.state, .clearing(session.id))
            XCTAssertEqual(gate.apply(.confirmStart(session.id, .confirmed(scope, .visible)), at: now), .none)
        }
    }

    func testPlatformInterruptionRevocationAndUnknownSourceInvalidateQueuedWork() throws {
        let otherRoom = LiveCaptureGate.Scope(
            conversationID: UUID(), sourceID: scope.sourceID, regionID: scope.regionID, purpose: scope.purpose
        )
        let cases: [(LiveCaptureGate.SourceStatus, LiveCaptureGate.EndReason)] = [
            (.permissionRevoked, .revoked),
            (.unknown, .unknownSource),
            (.confirmed(otherRoom, .visible), .sourceChanged)
        ]
        for (status, reason) in cases {
            var gate = LiveCaptureGate()
            let session = try begin(&gate, limit: .fifteenMinutes)
            let token = try confirm(&gate, session: session)
            XCTAssertEqual(gate.apply(.sourceChanged(session.id, .interrupted(scope)), at: now),
                           .cancelCaptureAndWork(session.id))
            XCTAssertEqual(gate.state, .paused(session))
            XCTAssertEqual(gate.apply(.work(token, .confirmed(scope, .visible)), at: now), .none)
            XCTAssertEqual(gate.apply(.sourceChanged(session.id, status), at: now), .cancelAndPurge(session.id, reason))
            XCTAssertEqual(gate.apply(.resume(session.id, .confirmed(scope, .visible)), at: now), .none)
        }
    }

    func testInterruptedGrantCannotBeCompletedByAnEarlierOSEvent() throws {
        var gate = LiveCaptureGate()
        let session = try begin(&gate, limit: .fiveMinutes)
        XCTAssertEqual(gate.apply(.sourceChanged(session.id, .interrupted(scope)), at: now),
                       .cancelAndPurge(session.id, .indicatorUnavailable))
        XCTAssertEqual(gate.apply(.confirmStart(session.id, .confirmed(scope, .visible)), at: now), .none)
        XCTAssertEqual(gate.state, .clearing(session.id))
    }

    func testDeadlineExpiresWithoutAFrameWhileWaitingOrPaused() throws {
        for pauseAfterGrant in [false, true] {
            var gate = LiveCaptureGate()
            let session = try begin(&gate, limit: .fiveMinutes)
            if pauseAfterGrant {
                _ = try confirm(&gate, session: session)
                XCTAssertEqual(gate.apply(.pause(session.id), at: now), .cancelCaptureAndWork(session.id))
            }
            XCTAssertEqual(gate.apply(.tick, at: session.deadline), .cancelAndPurge(session.id, .expired))
            XCTAssertEqual(gate.apply(.resume(session.id, .confirmed(scope, .visible)), at: session.deadline), .none)
        }
    }

    func testStopWaitsForCleanupAndAnOldSessionCannotAffectTheNextOne() throws {
        var gate = LiveCaptureGate()
        let oldSession = try begin(&gate, limit: .fiveMinutes)
        let old = try confirm(&gate, session: oldSession)
        XCTAssertEqual(gate.apply(.pause(oldSession.id), at: now), .cancelCaptureAndWork(oldSession.id))
        XCTAssertEqual(gate.apply(.stop(oldSession.id), at: now), .cancelAndPurge(oldSession.id, .stopped))
        XCTAssertEqual(gate.apply(.start(scope, .fiveMinutes), at: now), .none)
        XCTAssertEqual(gate.apply(.purged(oldSession.id), at: now), .none)
        XCTAssertEqual(gate.state, .idle)

        let newSession = try begin(&gate, limit: .fiveMinutes)
        XCTAssertNotEqual(oldSession.id, newSession.id)
        XCTAssertEqual(gate.apply(.confirmStart(oldSession.id, .confirmed(scope, .visible)), at: now), .none)
        let new = try confirm(&gate, session: newSession)
        XCTAssertEqual(gate.apply(.sourceChanged(oldSession.id, .permissionRevoked), at: now), .none)
        XCTAssertEqual(gate.apply(.work(old, .confirmed(scope, .visible)), at: now), .none)
        XCTAssertEqual(gate.apply(.work(new, .confirmed(scope, .visible)), at: now), .acceptWork)
        XCTAssertEqual(gate.apply(.work(new, .unknown), at: now), .cancelAndPurge(newSession.id, .unknownSource))
        XCTAssertEqual(gate.apply(.purged(oldSession.id), at: now), .none)
        XCTAssertEqual(gate.state, .clearing(newSession.id))
    }

    private func begin(_ gate: inout LiveCaptureGate, limit: LiveCaptureGate.TimeLimit) throws -> LiveCaptureGate.Lease {
        guard case let .requestOSGrant(lease) = gate.apply(.start(scope, limit), at: now) else {
            throw TestFailure.expectedGrantRequest
        }
        return lease
    }

    private func confirm(
        _ gate: inout LiveCaptureGate, session: LiveCaptureGate.Lease, at time: ContinuousClock.Instant? = nil
    ) throws -> LiveCaptureGate.WorkToken {
        guard case let .captureAuthorized(token) = gate.apply(.confirmStart(session.id, .confirmed(scope, .visible)),
                                                             at: time ?? now) else {
            throw TestFailure.expectedCapture
        }
        return token
    }
}
