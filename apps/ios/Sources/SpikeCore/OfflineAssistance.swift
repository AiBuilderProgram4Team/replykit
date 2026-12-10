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

struct OfflineReply: Codable, Equatable {
    let strategy: String
    let text: String
    let tradeoff: String

    static func isValidModelPair(_ replies: [Self]) -> Bool {
        isValidModelChoices(replies, allowedCount: 2...2)
    }

    static func isValidModelChoices(_ replies: [Self], allowedCount: ClosedRange<Int>) -> Bool {
        guard allowedCount.contains(replies.count) else { return false }
        let trimmed = { (value: String) in value.trimmingCharacters(in: .whitespacesAndNewlines) }
        let strategies = replies.map { trimmed($0.strategy).lowercased() }
        let drafts = replies.map { trimmed($0.text).lowercased() }
        return Set(strategies).count == replies.count && Set(drafts).count == replies.count && replies.allSatisfy { reply in
            [(reply.strategy, 120), (reply.text, 1500), (reply.tradeoff, 600)].allSatisfy { field, limit in
                !trimmed(field).isEmpty && field.utf8.count <= limit
            }
        }
    }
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

struct OfflineToneReview: Equatable {
    let advice: String
    let reason: String
    let tradeoff: String
    private let request: OfflineAssistanceRequest

    init?(snapshot: ManualSnapshot?, at now: Date) {
        guard let snapshot,
              let request = OfflineAssistanceRequest(action: .review, snapshot: snapshot, at: now)
        else { return nil }
        self.request = request
        let excerpt = snapshot.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasMultipleLines = excerpt.rangeOfCharacter(from: .newlines) != nil
        if hasMultipleLines || excerpt.count > 240 {
            advice = "回到 ReplyKit，只確認要檢查的那句。"
            reason = hasMultipleLines ? "片段有多行。" : "片段太長，難以判斷要檢查哪句。"
            tradeoff = "縮短片段能聚焦語氣。目前不知道哪一行是草稿。"
        } else if excerpt.range(
            of: #"(?i)^(?:你(?:必須|一定得|得立刻)|(?:請)?(?:馬上|立刻)(?=回|把|做|給|完成|處理|說|告訴)|把.{1,32}(?:改掉|刪掉|交出來)[。.!！]?$|you must\b|(?:reply|send|finish|fix)\b.{0,40}\b(?:now|immediately)\b)"#,
            options: .regularExpression
        ) != nil {
            advice = "若想減少催促感，可以說明期限或原因，再問對方是否方便。"
            reason = "開頭用了命令或催促的句型，例如「必須」或「馬上」。"
            tradeoff = "把原因說清楚會多幾個字。時間緊迫時可以保留直接說法，目前沒看到完整對話。"
        } else if excerpt.range(of: #"[!！?？]{2,}"#, options: .regularExpression) != nil {
            advice = "若想降低語氣強度，試著把重複標點減成一個，保留原本的意思。"
            reason = "片段裡有連續的問號或驚嘆號，閱讀時會加重語氣。"
            tradeoff = "少用標點會比較平和，也可能減弱急迫感。對方的感受仍不確定。"
        } else {
            advice = "如果這句符合你的意思，可以保留原句。"
            reason = "這段沒有明顯的命令開頭或重複標點。"
            tradeoff = "原句較精簡。重要請求可以補一句原因，實際語氣仍取決於對話情境。"
        }
    }

    func matches(snapshot: ManualSnapshot?, at now: Date) -> Bool {
        OfflineAssistanceRequest(action: .review, snapshot: snapshot, at: now) == request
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
