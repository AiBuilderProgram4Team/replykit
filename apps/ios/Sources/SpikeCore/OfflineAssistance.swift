import Foundation

enum AssistanceAction: String, CaseIterable {
    case reply = "Reply"
    case understand = "Understand"
    case review = "Review"
}

fileprivate struct OfflineAssistanceRequest: Equatable {
    let action: AssistanceAction
    let context: ContextSnapshot
    let expiresAt: Date

    init?(action: AssistanceAction, snapshot: ManualSnapshot?, at now: Date) {
        guard let snapshot, let context = snapshot.context(at: now) else { return nil }
        self.action = action
        self.context = context
        expiresAt = snapshot.expiresAt
    }
}

struct OfflineReply: Equatable {
    let strategy: String
    let text: String
    let tradeoff: String
}

struct OfflineSuggestion: Equatable {
    enum Answer: Equatable {
        case reply(primary: OfflineReply, alternate: OfflineReply)
        case understand(fact: String, unknown: String)
        case review(guidance: String)
    }

    let answer: Answer
    fileprivate let request: OfflineAssistanceRequest
    var action: AssistanceAction { request.action }
    var expiresAt: Date { request.expiresAt }

    var text: String {
        switch answer {
        case let .reply(primary, _): primary.text
        case let .understand(fact, unknown): fact + " " + unknown
        case let .review(guidance): guidance
        }
    }

    fileprivate init(request: OfflineAssistanceRequest) {
        self.request = request
        let hasQuestion = request.context.messages.contains { message in
            message.text.contains("?") || message.text.contains("？")
        }
        switch request.action {
        case .reply:
            answer = .reply(
                primary: OfflineReply(
                    strategy: "Acknowledge first",
                    text: hasQuestion ? "Let me check and get back to you." : "Thanks for the update.",
                    tradeoff: "Keeps the reply brief. Details can wait for a follow-up."
                ),
                alternate: OfflineReply(
                    strategy: "Clarify next steps",
                    text: "Is there anything you need me to confirm?",
                    tradeoff: "Clarifies expectations and adds another turn."
                )
            )
        case .understand:
            answer = .understand(
                fact: hasQuestion ? "A question mark appears in the selected text."
                                  : "The selected text contains no question mark.",
                unknown: "The speaker’s intent is unknown."
            )
        case .review:
            answer = .review(
                guidance: "Keep your original if it already matches your intent. Check names, dates, and commitments."
            )
        }
    }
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
        snapshot?.context(at: now) != nil
    }

    mutating func request(_ action: AssistanceAction, snapshot: ManualSnapshot?, at now: Date) {
        guard let request = OfflineAssistanceRequest(action: action, snapshot: snapshot, at: now) else {
            state = .contextChanged
            return
        }

        state = .result(OfflineSuggestion(request: request))
    }

    mutating func recheck(snapshot: ManualSnapshot?, at now: Date) {
        guard case let .result(suggestion) = state else { return }
        if OfflineAssistanceRequest(action: suggestion.action, snapshot: snapshot, at: now) != suggestion.request {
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
