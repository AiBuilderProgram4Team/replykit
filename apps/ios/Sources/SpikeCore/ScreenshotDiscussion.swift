import Foundation

struct ScreenshotDiscussion {
    static let maxQuestions = 4
    static let maxQuestionBytes = 600
    static let maxDraftBytes = 1500

    struct Response: Equatable, Sendable {
        let answer: String
        let replyDraft: String?

        fileprivate var isValid: Bool {
            !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && answer.utf8.count <= 3_000
                && (replyDraft.map {
                    !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        && $0.utf8.count <= ScreenshotDiscussion.maxDraftBytes
                } ?? true)
        }
    }

    struct Turn: Identifiable, Equatable, Sendable {
        let id: UUID
        let question: String
        let requestedDraft: Bool
        let response: Response
    }

    struct Question: Equatable, Sendable {
        fileprivate let id: UUID
        let text: String
        let excerpt: String
        let history: [Turn]
        let includeDraft: Bool
    }

    struct ClipboardReply {
        let text: String
        let expiresAt: Date
    }

    struct ReplyCandidate: Identifiable, Equatable {
        fileprivate let reply: OfflineReply
        fileprivate let revision: UUID
        var id: String { reply.strategy }
        var text: String { reply.text }
        var strategy: String { reply.strategy }
        var tradeoff: String { reply.tradeoff }
    }

    private struct Session {
        let excerpt: ManualSnapshot
        var turns: [Turn] = []
        var pending: Question?
    }

    private var session: Session?
    var turns: [Turn] { session?.turns ?? [] }

    @discardableResult
    mutating func confirm(_ text: String, capturedAt: Date, at now: Date) -> Bool {
        clear()
        let excerpt = ManualSnapshot(text: text.trimmingCharacters(in: .whitespacesAndNewlines), createdAt: capturedAt)
        guard excerpt.containsValidText, excerpt.isCurrent(at: now) else { return false }
        session = Session(excerpt: excerpt)
        return true
    }

    mutating func clear() {
        session = nil
    }

    mutating func resetQuestions() {
        session?.turns.removeAll()
        session?.pending = nil
    }

    func confirmedText(at now: Date) -> String? {
        currentExcerpt(at: now)?.text
    }

    func confirmedRevision(at now: Date) -> UUID? {
        currentExcerpt(at: now)?.revision
    }

    func confirmedExpiry(at now: Date) -> Date? {
        currentExcerpt(at: now)?.expiresAt
    }

    func replies(at now: Date) -> [ReplyCandidate] {
        guard let revision = currentExcerpt(at: now)?.revision,
              case let .reply(primary, alternate) = offline(.reply, at: now) else { return [] }
        return [ReplyCandidate(reply: primary, revision: revision), ReplyCandidate(reply: alternate, revision: revision)]
    }

    func understanding(at now: Date) -> OfflineSuggestion.Answer? {
        offline(.understand, at: now)
    }

    func review(_ draft: String, at now: Date) -> OfflineToneReview? {
        guard let excerpt = currentExcerpt(at: now), draft.utf8.count <= Self.maxDraftBytes else { return nil }
        let snapshot = ManualSnapshot(text: draft, createdAt: excerpt.createdAt)
        return OfflineToneReview(snapshot: snapshot, at: now)
    }

    mutating func beginQuestion(_ text: String, includeDraft: Bool = false, at now: Date) -> Question? {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let excerpt = currentExcerpt(at: now), session?.pending == nil, turns.count < Self.maxQuestions,
              !prompt.isEmpty, prompt.utf8.count <= Self.maxQuestionBytes else { return nil }
        let question = Question(id: UUID(), text: prompt, excerpt: excerpt.text, history: turns, includeDraft: includeDraft)
        session?.pending = question
        return question
    }

    @discardableResult
    mutating func accept(_ response: Response, for question: Question, at now: Date) -> Bool {
        guard session?.pending?.id == question.id else { return false }
        cancelQuestion(question)
        guard currentExcerpt(at: now) != nil else { return false }
        var draft = question.includeDraft ? response.replyDraft : nil
        if question.includeDraft, let instruction = Self.draftingRequest(in: question.text) {
            guard Self.comparableText(response.answer) != instruction else { return false }
            if let proposed = draft, Self.comparableText(proposed).contains(instruction) { draft = nil }
        }
        let approved = Response(answer: response.answer, replyDraft: draft)
        guard approved.isValid else { return false }
        session?.turns.append(Turn(id: question.id, question: question.text, requestedDraft: question.includeDraft,
                                  response: approved))
        return true
    }

    private static func draftingRequest(in text: String) -> String? {
        let closingQuotes: [Character: Character] = ["\"": "\"", "“": "”", "「": "」", "『": "』", "‘": "’", "'": "'"]
        if let first = text.first, let last = closingQuotes[first],
           text.dropFirst().firstIndex(of: last) == text.indices.last { return nil }
        let request = comparableText(text)
        let cues = #"\b(?:write|draft|compose) (?:me )?(?:a|an|my|the) (?:[a-z]+[ ,]+){0,4}(?:reply|response|message)\b|幫我(?:寫|擬|草擬|改寫).{0,14}(?:回覆|回信|訊息|草稿|直接傳)|用(?:一句|一段).{0,16}(?:回覆|回應|回信)"#
        return request.range(of: cues, options: .regularExpression) == nil ? nil : request
    }

    private static func comparableText(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
    }

    mutating func cancelQuestion(_ question: Question) {
        guard session?.pending?.id == question.id else { return }
        session?.pending = nil
    }

    func copyReply(_ reply: ReplyCandidate, at now: Date) -> ClipboardReply? {
        guard currentExcerpt(at: now)?.revision == reply.revision else { return nil }
        return clipboard(reply.text, at: now)
    }

    func copyDraft(for turn: Turn, at now: Date) -> ClipboardReply? {
        guard let current = turns.first(where: { $0.id == turn.id }), let draft = current.response.replyDraft else {
            return nil
        }
        return clipboard(draft, at: now)
    }

    private func currentExcerpt(at now: Date) -> ManualSnapshot? {
        guard let excerpt = session?.excerpt, excerpt.isCurrent(at: now) else { return nil }
        return excerpt
    }

    private func offline(_ action: AssistanceAction, at now: Date) -> OfflineSuggestion.Answer? {
        guard let excerpt = currentExcerpt(at: now) else { return nil }
        var assistance = OfflineAssistance()
        assistance.request(
            action, snapshot: excerpt, at: now, language: .traditionalChinese,
            replyLanguage: .forReply(to: excerpt.text)
        )
        guard case let .result(suggestion) = assistance.state else { return nil }
        return suggestion.answer
    }

    private func clipboard(_ text: String, at now: Date) -> ClipboardReply? {
        guard let excerpt = currentExcerpt(at: now) else { return nil }
        return ClipboardReply(text: text, expiresAt: min(excerpt.expiresAt, now.addingTimeInterval(120)))
    }
}
