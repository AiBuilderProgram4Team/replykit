import Foundation

struct LiveCaptureGate {
    enum TimeLimit: Int {
        case fiveMinutes = 5
        case fifteenMinutes = 15
        case thirtyMinutes = 30
    }

    struct Scope: Equatable {
        enum Purpose {
            case draftReview
            case suggestionRefresh
        }

        let conversationID: UUID
        let sourceID: UUID
        let regionID: UUID
        let purpose: Purpose
    }

    struct SessionID: Equatable {
        fileprivate let value = UUID()
    }

    struct Lease: Equatable {
        let id: SessionID
        let scope: Scope
        let deadline: ContinuousClock.Instant
    }

    struct WorkToken: Equatable {
        let sessionID: SessionID
        fileprivate let revision = UUID()
    }

    enum Indicator {
        case visible
        case notVisible
    }

    enum SourceStatus {
        case confirmed(Scope, Indicator)
        case interrupted(Scope)
        case permissionRevoked
        case unknown
        case unsupported
    }

    enum State: Equatable {
        case idle
        case awaitingGrant(Lease)
        case capturing(Lease, WorkToken)
        case paused(Lease)
        case clearing(SessionID)

        fileprivate var lease: Lease? {
            switch self {
            case let .awaitingGrant(lease), let .capturing(lease, _), let .paused(lease): lease
            case .idle, .clearing: nil
            }
        }
    }

    enum Event {
        case start(Scope, TimeLimit)
        case confirmStart(SessionID, SourceStatus)
        case sourceChanged(SessionID, SourceStatus)
        case pause(SessionID)
        case resume(SessionID, SourceStatus)
        case work(WorkToken, SourceStatus)
        case stop(SessionID)
        case tick
        case purged(SessionID)
    }

    enum EndReason: Equatable {
        case stopped
        case expired
        case revoked
        case unknownSource
        case sourceChanged
        case indicatorUnavailable
        case unsupported
    }

    enum Effect: Equatable {
        case none
        case requestOSGrant(Lease)
        case captureAuthorized(WorkToken)
        case acceptWork
        case cancelCaptureAndWork(SessionID)
        case cancelAndPurge(SessionID, EndReason)
    }

    private(set) var state: State = .idle

    mutating func apply(_ event: Event, at now: ContinuousClock.Instant) -> Effect {
        if let lease = state.lease, now >= lease.deadline {
            return finish(lease, reason: .expired)
        }

        switch (state, event) {
        case let (.idle, .start(scope, limit)):
            let lease = Lease(id: SessionID(), scope: scope, deadline: now.advanced(by: .seconds(limit.rawValue * 60)))
            state = .awaitingGrant(lease)
            return .requestOSGrant(lease)
        case let (.awaitingGrant(lease), .confirmStart(id, source)) where lease.id == id:
            return check(source, for: lease, during: .confirmStart)
        case let (.paused(lease), .resume(id, source)) where lease.id == id:
            return check(source, for: lease, during: .resume)
        case let (.capturing(lease, _), .pause(id)) where lease.id == id:
            return pause(lease)
        case let (.capturing(lease, current), .work(token, source)) where token == current:
            return check(source, for: lease, during: .work)
        case let (_, .sourceChanged(id, source)):
            guard let lease = state.lease, lease.id == id else { return .none }
            return check(source, for: lease, during: .observation)
        case let (_, .stop(id)):
            guard let lease = state.lease, lease.id == id else { return .none }
            return finish(lease, reason: .stopped)
        case let (.clearing(current), .purged(id)) where id == current:
            state = .idle
            return .none
        default:
            return .none
        }
    }

    private enum SourceCheck {
        case confirmStart
        case resume
        case work
        case observation
    }

    private mutating func check(_ source: SourceStatus, for lease: Lease, during check: SourceCheck) -> Effect {
        switch source {
        case let .confirmed(scope, _), let .interrupted(scope):
            guard lease.scope == scope else { return finish(lease, reason: .sourceChanged) }
        case .permissionRevoked: return finish(lease, reason: .revoked)
        case .unknown: return finish(lease, reason: .unknownSource)
        case .unsupported: return finish(lease, reason: .unsupported)
        }

        if case .confirmed(_, .visible) = source {
            switch check {
            case .confirmStart, .resume:
                let token = WorkToken(sessionID: lease.id)
                state = .capturing(lease, token)
                return .captureAuthorized(token)
            case .work: return .acceptWork
            case .observation: return .none
            }
        }

        switch state {
        case .awaitingGrant: return finish(lease, reason: .indicatorUnavailable)
        case .capturing: return pause(lease)
        case .paused, .idle, .clearing: return .none
        }
    }

    private mutating func pause(_ lease: Lease) -> Effect {
        state = .paused(lease)
        return .cancelCaptureAndWork(lease.id)
    }

    private mutating func finish(_ lease: Lease, reason: EndReason) -> Effect {
        state = .clearing(lease.id)
        return .cancelAndPurge(lease.id, reason)
    }
}
