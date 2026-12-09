import SwiftUI

struct OutcomeReviewSource: Identifiable {
    let id = UUID()
    let scope: PreferenceScope
    let sessionID: UUID
    let version: Int
    let segment: CaptureSession.Segment
    let expiresAt: Date
}

struct OutcomeReviewView: View {
    private struct SavedGoal: Equatable, Identifiable {
        let id: LocalCommunicationGoal.ID
        let evidenceID: UUID
        let consent: PreferenceConsent
        let value: String
        let expiresAt: Date

        init(_ goal: LocalCommunicationGoal, consent: PreferenceConsent) {
            id = goal.id
            evidenceID = goal.evidenceID
            self.consent = consent
            value = goal.value
            expiresAt = min(goal.expiresAt, consent.expiresAt)
        }
    }

    private enum GoalInput: Equatable {
        case manual(String)
        case saved(SavedGoal)

        var value: String {
            switch self {
            case let .manual(value): value
            case let .saved(goal): goal.value
            }
        }

        var saved: SavedGoal? {
            if case let .saved(goal) = self { return goal }
            return nil
        }
    }

    private enum SavedGoalStatus {
        case unavailable
        case tooLong

        var message: LocalizedStringKey {
            switch self {
            case .unavailable: "這段對話目前沒有可用的已儲存目標。你可以自行輸入。"
            case .tooLong: "這項已儲存目標過長，請選擇其他目標或自行輸入。"
            }
        }
    }

    private struct Input: Equatable {
        var goal: GoalInput = .manual("")
        var outgoing: UUID?
        var reply: UUID?
        var actualSend = false
        var linkedReply = false
    }

    private struct Assessment {
        let input: Input
        let consent: RelationshipOutcome.ReviewConsent
        let review: RelationshipOutcome.Review
        var record: RelationshipOutcome.Record?
    }

    @Environment(\.dismiss) private var dismiss
    @State private var input = Input()
    @State private var assessment: Assessment?
    @State private var savedGoals: [SavedGoal] = []
    @State private var savedGoalStatus: SavedGoalStatus?
    let source: OutcomeReviewSource
    let isCurrent: (Date) -> Bool

    private var manualGoal: Binding<String> {
        Binding(get: { input.goal.value }, set: { input.goal = .manual($0) })
    }

    private var nextGoalExpiry: Date? {
        (savedGoals.map(\.expiresAt) + [input.goal.saved?.expiresAt].compactMap { $0 }).min()
    }

    private var selectedOutgoing: Binding<UUID?> {
        Binding(get: { input.outgoing }, set: {
            input.outgoing = $0
            input.actualSend = false
            input.linkedReply = false
        })
    }

    private var selectedReply: Binding<UUID?> {
        Binding(get: { input.reply }, set: {
            input.reply = $0
            input.linkedReply = false
        })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    goalInput
                    Picker("已送出的訊息", selection: selectedOutgoing) {
                        Text("選擇已送出的訊息").tag(UUID?.none)
                        ForEach(source.segment.lines.filter { $0.speaker == .me }) { line in
                            Text(line.text).tag(Optional(line.id))
                        }
                    }
                    .privacySensitive()
                    if input.outgoing != nil {
                        Toggle("我確認這則訊息已送出", isOn: $input.actualSend)
                    }
                    Picker("後續回覆", selection: selectedReply) {
                        Text("沒有看到後續回覆").tag(UUID?.none)
                        ForEach(source.segment.lines.filter { $0.speaker == .other }) { line in
                            Text(line.text).tag(Optional(line.id))
                        }
                    }
                    .privacySensitive()
                    if input.outgoing != nil && input.reply != nil {
                        Toggle("我確認這則回覆對應上面的訊息", isOn: $input.linkedReply)
                    }
                    Button("查看溝通結果", action: evaluate)
                        .accessibilityIdentifier("evaluateOutcome")
                        .disabled(input.goal.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } header: {
                    Text("你看到的對話")
                } footer: {
                    Text("關閉畫面或結束整理對話後，這份回顧就會清除。")
                }

                if let assessment, assessment.input == input {
                    outcome(assessment)
                }
            }
            .navigationTitle("回顧溝通結果")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .onChange(of: input) {
                if assessment?.input != input { assessment = nil }
            }
            .task(id: nextGoalExpiry) {
                guard let deadline = nextGoalExpiry else { return }
                do {
                    while deadline > Date() {
                        try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
                    }
                    try Task.checkCancellation()
                } catch { return }
                let now = Date()
                if let saved = input.goal.saved, saved.expiresAt <= now {
                    invalidateSavedGoal()
                } else {
                    savedGoals.removeAll { $0.expiresAt <= now }
                }
            }
        }
    }

    @ViewBuilder
    private var goalInput: some View {
        if let saved = input.goal.saved {
            Text(saved.value)
                .accessibilityIdentifier("selectedSavedOutcomeGoal")
                .privacySensitive()
            Button("改為自行輸入") {
                input.goal = .manual("")
                savedGoals = []
                savedGoalStatus = nil
            }
        } else {
            TextField("原本想達成什麼？", text: manualGoal)
                .accessibilityIdentifier("outcomeGoal")
                .privacySensitive()
        }
        if savedGoals.isEmpty {
            Button("選用已儲存的溝通目標", action: showSavedGoals)
                .accessibilityIdentifier("chooseSavedOutcomeGoal")
        } else {
            Text("最多顯示這段對話最近 \(LocalPreferenceStore.recentCommunicationGoalLimit) 個已儲存目標。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            ForEach(savedGoals) { goal in
                Button(goal.value) { selectSavedGoal(goal) }
                    .lineLimit(2)
                    .accessibilityIdentifier("selectSavedOutcomeGoal")
                    .privacySensitive()
            }
            Button("取消選用") { savedGoals = [] }
        }
        if let savedGoalStatus {
            Text(savedGoalStatus.message)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func outcome(_ assessment: Assessment) -> some View {
        if let record = assessment.record {
            Section("已確認的結果") {
                Text(label(for: record.outcome))
                    .font(.headline)
                LabeledContent("原本的目標", value: record.goal)
                    .privacySensitive()
                Text("這份結果只反映你觀察到的回覆。")
                    .foregroundStyle(.secondary)
            }
        } else {
            Section("溝通結果") {
                switch assessment.review {
                case .unknown:
                    Text("目前無法判定。需要確認已送出的訊息和對應的後續回覆。")
                        .accessibilityIdentifier("outcomeUnknown")
                case .needsConfirmation:
                    Text("依你觀察，這次對話有達成原本的目標嗎？")
                    Button(label(for: .achieved)) { confirm(.achieved) }
                        .accessibilityIdentifier("confirmGoalAchieved")
                    Button(label(for: .notAchieved)) { confirm(.notAchieved) }
                        .accessibilityIdentifier("confirmGoalNotAchieved")
                    Button(label(for: .ambiguous)) { confirm(.ambiguous) }
                }
            }
        }
    }

    private func showSavedGoals() {
        guard let now = currentReviewTime() else { return }
        do {
            guard let store = try LocalMemoryPersistence.open(),
                  let consent = try store.activeConsent(for: source.scope, at: now) else {
                invalidateSavedGoal()
                return
            }
            let loaded = try store.recentCommunicationGoals(for: consent, at: now).map { SavedGoal($0, consent: consent) }
            guard let shownAt = currentReviewTime() else { return }
            guard shownAt >= now else { invalidateSavedGoal(); return }
            savedGoals = loaded.filter { shownAt < $0.expiresAt }
            savedGoalStatus = savedGoals.isEmpty ? .unavailable : nil
        } catch {
            invalidateSavedGoal()
        }
    }

    private func selectSavedGoal(_ goal: SavedGoal) {
        guard savedGoals.contains(goal), let resolved = resolve(.saved(goal)) else { return }
        guard RelationshipOutcome.canEvaluate(goal: resolved.value) else {
            savedGoals = []
            savedGoalStatus = .tooLong
            return
        }
        input.goal = .saved(goal)
        savedGoals = []
        savedGoalStatus = nil
    }

    private func currentReviewTime() -> Date? {
        let now = Date()
        guard isCurrent(now) else { dismiss(); return nil }
        return now
    }

    private func resolve(_ goalInput: GoalInput) -> (value: String, checkedAt: Date)? {
        guard let now = currentReviewTime() else { return nil }
        guard let goal = goalInput.saved else { return (goalInput.value, now) }
        guard goal.consent.scope == source.scope, now < goal.expiresAt,
              let store = try? LocalMemoryPersistence.open(),
              let verified = try? store.communicationGoal(
                  goal.id, expectedEvidenceID: goal.evidenceID, for: goal.consent, at: now
              ) else {
            invalidateSavedGoal()
            return nil
        }
        guard let checkedAt = currentReviewTime() else { return nil }
        guard checkedAt >= now, checkedAt < goal.expiresAt else { invalidateSavedGoal(); return nil }
        return (verified.value, checkedAt)
    }

    private func invalidateSavedGoal() {
        if input.goal.saved != nil { input.goal = .manual("") }
        assessment = nil
        savedGoals = []
        savedGoalStatus = .unavailable
    }

    private func evaluate() {
        guard let (goal, now) = resolve(input.goal) else { return }
        let expiresAt = min(source.expiresAt, input.goal.saved?.expiresAt ?? source.expiresAt)
        let grant = RelationshipOutcome.ReviewConsent(scope: source.scope, grantedAt: now, expiresAt: expiresAt)
        let (outgoing, replies) = observations()
        let review = RelationshipOutcome.evaluate(scope: source.scope, goal: goal, outgoing: outgoing, replies: replies,
                                                  consent: grant, at: now)
        assessment = Assessment(input: input, consent: grant, review: review)
    }

    private func confirm(_ label: RelationshipOutcome.GoalOutcome) {
        guard var current = assessment, current.input == input,
              case let .needsConfirmation(pending) = current.review,
              let (goal, now) = resolve(input.goal), goal == pending.goal else { return }
        let (outgoing, replies) = observations()
        current.record = RelationshipOutcome.confirm(
            pending, as: label, outgoing: outgoing, replies: replies, consent: current.consent, at: now
        )
        assessment = current
    }

    private func observations() -> (RelationshipOutcome.Observation?, [RelationshipOutcome.Observation]) {
        guard input.actualSend, let outgoing = observation(input.outgoing, direction: .outgoing) else { return (nil, []) }
        let reply = input.linkedReply ? observation(input.reply, direction: .incoming, replyingTo: outgoing.id) : nil
        return (outgoing, reply.map { [$0] } ?? [])
    }

    private func observation(_ id: UUID?, direction: RelationshipOutcome.Direction, replyingTo: UUID? = nil) -> RelationshipOutcome.Observation? {
        guard let id, let index = source.segment.lines.firstIndex(where: { $0.id == id }),
              let provenance = source.segment.lines[index].sources.first else { return nil }
        return RelationshipOutcome.Observation(
            id: provenance.messageID, scope: source.scope, direction: direction, observedAt: provenance.observedAt,
            position: .segment(id: source.segment.id, version: source.version, order: index), replyingTo: replyingTo
        )
    }

    private func label(for outcome: RelationshipOutcome.GoalOutcome) -> LocalizedStringKey {
        switch outcome {
        case .achieved: "達成目標"
        case .notAchieved: "未達成目標"
        case .ambiguous: "還不確定"
        }
    }
}
