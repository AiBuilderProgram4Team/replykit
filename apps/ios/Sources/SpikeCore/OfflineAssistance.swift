import Foundation

enum AssistanceAction: String, CaseIterable {
    case reply = "Reply"
    case understand = "Understand"
    case review = "Review"
}

struct OfflineSuggestion: Equatable {
    let action: AssistanceAction
    let text: String
    let expiresAt: Date
    fileprivate let snapshotRevision: UUID
}

struct OfflineAssistance {
    enum State: Equatable {
        case idle
        case result(OfflineSuggestion)
        case cancelled
        case contextChanged
    }

    private(set) var state: State = .idle

    static func canRequest(snapshot: ManualSnapshot?, at now: Date) -> Bool {
        guard let snapshot else { return false }
        return snapshot.revision != nil && snapshot.containsValidText && snapshot.isCurrent(at: now)
    }

    mutating func request(_ action: AssistanceAction, snapshot: ManualSnapshot?, at now: Date) {
        guard let snapshot, let revision = snapshot.revision,
              Self.canRequest(snapshot: snapshot, at: now) else {
            state = .contextChanged
            return
        }

        let hasQuestion = snapshot.text.contains("?") || snapshot.text.contains("？")
        let text: String
        switch action {
        case .reply:
            text = hasQuestion ? "Let me check and get back to you." : "Thanks for the update."
        case .understand:
            text = hasQuestion ? "There is a question. The speaker’s intent is unknown."
                               : "No question mark detected. The speaker’s intent is unknown."
        case .review:
            text = "Check the names, dates, and commitments before sending."
        }

        state = .result(.init(
            action: action, text: text, expiresAt: snapshot.expiresAt, snapshotRevision: revision
        ))
    }

    mutating func recheck(snapshot: ManualSnapshot?, at now: Date) {
        guard case let .result(suggestion) = state else { return }
        if !Self.canRequest(snapshot: snapshot, at: now)
            || snapshot?.revision != suggestion.snapshotRevision || snapshot?.expiresAt != suggestion.expiresAt {
            state = .contextChanged
        }
    }

    mutating func cancel() {
        state = .cancelled
    }

    mutating func copy(snapshot: ManualSnapshot?, at now: Date) -> OfflineSuggestion? {
        recheck(snapshot: snapshot, at: now)
        if case let .result(suggestion) = state { return suggestion }
        return nil
    }
}
