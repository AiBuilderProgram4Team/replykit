import Foundation

enum AssistanceAction: String, CaseIterable {
    case reply = "Reply"
    case understand = "Understand"
    case review = "Review"
}

enum OfflineResponseLanguage {
    case english
    case traditionalChinese

    static func forReply(to text: String) -> Self {
        let hasHan = text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
        let hasKana = text.range(of: #"[\p{Hiragana}\p{Katakana}]"#, options: .regularExpression) != nil
        return hasHan && !hasKana ? .traditionalChinese : .english
    }

    func replyTexts(hasQuestion: Bool) -> (primary: String, alternate: String) {
        switch self {
        case .english:
            (hasQuestion ? "Let me check and get back to you." : "Thanks for the update.",
             "Is there anything you need me to confirm?")
        case .traditionalChinese:
            (hasQuestion ? "我先確認一下，再回覆你。" : "收到，謝謝你告訴我。",
             "有沒有需要我先確認的事？")
        }
    }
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

    fileprivate init(
        request: OfflineAssistanceRequest,
        language: OfflineResponseLanguage,
        replyLanguage: OfflineResponseLanguage
    ) {
        self.request = request
        let hasQuestion = request.context.messages.contains { message in
            message.text.contains("?") || message.text.contains("？")
        }
        let usesChineseLabels = language == .traditionalChinese
        switch request.action {
        case .reply:
            let texts = replyLanguage.replyTexts(hasQuestion: hasQuestion)
            answer = .reply(
                primary: OfflineReply(
                    strategy: usesChineseLabels ? "先回覆收到" : "Acknowledge first",
                    text: texts.primary,
                    tradeoff: usesChineseLabels ? "先簡短回覆，細節可以留到下一則訊息。"
                        : "Keeps the reply brief. Details can wait for a follow-up."
                ),
                alternate: OfflineReply(
                    strategy: usesChineseLabels ? "釐清下一步" : "Clarify next steps",
                    text: texts.alternate,
                    tradeoff: usesChineseLabels ? "把需要確認的事問清楚，但會多一輪對話。"
                        : "Clarifies expectations and adds another turn."
                )
            )
        case .understand:
            switch language {
            case .english:
                answer = .understand(
                    fact: hasQuestion ? "A question mark appears in the selected text."
                                      : "The selected text contains no question mark.",
                    unknown: "The speaker’s intent is unknown."
                )
            case .traditionalChinese:
                answer = .understand(
                    fact: hasQuestion ? "選取的文字裡有問號。" : "選取的文字裡沒有問號。",
                    unknown: "說話者的意圖仍不確定。"
                )
            }
        case .review:
            answer = .review(
                guidance: usesChineseLabels ? "如果原句已符合你的意思，可以保留。送出前請確認人名、日期和承諾。"
                    : "Keep your original if it already matches your intent. Check names, dates, and commitments."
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

    mutating func request(
        _ action: AssistanceAction,
        snapshot: ManualSnapshot?,
        at now: Date,
        language: OfflineResponseLanguage = .english,
        replyLanguage: OfflineResponseLanguage? = nil
    ) {
        guard let request = OfflineAssistanceRequest(action: action, snapshot: snapshot, at: now) else {
            state = .contextChanged
            return
        }

        state = .result(OfflineSuggestion(request: request, language: language, replyLanguage: replyLanguage ?? language))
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
