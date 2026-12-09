import Foundation

enum RelationshipOutcome {
    enum Direction: Hashable { case outgoing, incoming }

    enum Position: Hashable {
        case messageTime(Date)
        case segment(id: UUID, version: Int, order: Int)

        fileprivate func isValid(observedAt: Date) -> Bool {
            switch self {
            case let .messageTime(sentAt):
                sentAt.timeIntervalSinceReferenceDate.isFinite && sentAt <= observedAt
            case let .segment(_, version, order):
                version >= 0 && order >= 0
            }
        }

        fileprivate func precedes(_ other: Self) -> Bool {
            switch (self, other) {
            case let (.messageTime(sentAt), .messageTime(replyAt)):
                sentAt < replyAt
            case let (.segment(id, version, order), .segment(replyID, replyVersion, replyOrder)):
                id == replyID && version == replyVersion && order < replyOrder
            default:
                false
            }
        }
    }

    struct Observation: Hashable {
        let id: UUID
        let scope: PreferenceScope
        let direction: Direction
        let observedAt: Date
        let position: Position
        let replyingTo: UUID?

        init(
            id: UUID = UUID(), scope: PreferenceScope, direction: Direction,
            observedAt: Date, position: Position, replyingTo: UUID? = nil
        ) {
            self.id = id
            self.scope = scope
            self.direction = direction
            self.observedAt = observedAt
            self.position = position
            self.replyingTo = replyingTo
        }

        fileprivate func isValid(at now: Date) -> Bool {
            observedAt.timeIntervalSinceReferenceDate.isFinite && observedAt <= now
                && position.isValid(observedAt: observedAt)
        }
    }

    struct ReviewConsent: Equatable {
        let scope: PreferenceScope
        let id: UUID
        let grantedAt: Date
        let expiresAt: Date

        init(scope: PreferenceScope, id: UUID = UUID(), grantedAt: Date, expiresAt: Date) {
            self.scope = scope
            self.id = id
            self.grantedAt = grantedAt
            self.expiresAt = expiresAt
        }

        fileprivate func isCurrent(at now: Date) -> Bool {
            now.timeIntervalSinceReferenceDate.isFinite && grantedAt.timeIntervalSinceReferenceDate.isFinite
                && expiresAt.timeIntervalSinceReferenceDate.isFinite && grantedAt <= now && now < expiresAt
        }
    }

    enum Reason: Equatable {
        case inactiveConsent, invalidGoal, outgoingNotObserved, noReply, conflictingEvidence
    }

    enum Review: Equatable {
        case unknown(Reason)
        case needsConfirmation(Pending)
    }

    enum GoalOutcome: Equatable { case achieved, notAchieved, ambiguous }

    enum Limitation: Equatable { case observationOnly }

    struct Pending: Equatable {
        let scope: PreferenceScope
        let goal: String
        let outgoing: Observation
        let reply: Observation
        fileprivate let consent: ReviewConsent
        fileprivate let preparedAt: Date
    }

    struct Record: Equatable {
        let scope: PreferenceScope
        let goal: String
        let outgoing: Observation
        let reply: Observation
        let outcome: GoalOutcome
        let confirmedAt: Date
        let limitation: Limitation = .observationOnly

        fileprivate init(pending: Pending, outcome: GoalOutcome, confirmedAt: Date) {
            scope = pending.scope
            goal = pending.goal
            outgoing = pending.outgoing
            reply = pending.reply
            self.outcome = outcome
            self.confirmedAt = confirmedAt
        }
    }

    static func canEvaluate(goal: String) -> Bool {
        goal.utf8.count <= 8_000 && !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func evaluate(
        scope: PreferenceScope, goal: String, outgoing: Observation?, replies: [Observation],
        consent: ReviewConsent?, at now: Date
    ) -> Review {
        guard let consent, consent.scope == scope, consent.isCurrent(at: now) else {
            return .unknown(.inactiveConsent)
        }
        guard canEvaluate(goal: goal) else {
            return .unknown(.invalidGoal)
        }
        guard let outgoing, outgoing.scope == scope, outgoing.direction == .outgoing, outgoing.isValid(at: now) else {
            return .unknown(.outgoingNotObserved)
        }

        let scoped = replies.filter { $0.scope == scope }
        let linked = Set(scoped.filter { $0.replyingTo == outgoing.id })
        guard let reply = linked.first else { return .unknown(.noReply) }
        guard linked.count == 1, reply.id != outgoing.id, reply.direction == .incoming,
              reply.isValid(at: now), outgoing.position.precedes(reply.position),
              !scoped.contains(where: { $0.id == reply.id && $0 != reply }),
              !scoped.contains(where: { $0.id == outgoing.id && $0 != outgoing })
        else { return .unknown(.conflictingEvidence) }

        return .needsConfirmation(Pending(
            scope: scope, goal: goal, outgoing: outgoing, reply: reply, consent: consent, preparedAt: now
        ))
    }

    static func confirm(
        _ pending: Pending, as outcome: GoalOutcome, outgoing: Observation?,
        replies: [Observation], consent: ReviewConsent?, at now: Date
    ) -> Record? {
        guard now >= pending.preparedAt, consent == pending.consent,
              case let .needsConfirmation(current) = evaluate(
                  scope: pending.scope, goal: pending.goal, outgoing: outgoing, replies: replies, consent: consent, at: now
              ),
              current.outgoing == pending.outgoing, current.reply == pending.reply
        else { return nil }
        return Record(pending: pending, outcome: outcome, confirmedAt: now)
    }
}
