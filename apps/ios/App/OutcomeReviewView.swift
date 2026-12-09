import SwiftUI

struct OutcomeReviewSource: Identifiable {
    let id = UUID()
    let scope: PreferenceScope
    let version: Int
    let segment: CaptureSession.Segment
    let expiresAt: Date
}

struct OutcomeReviewView: View {
    private struct Input: Equatable {
        var goal = ""
        var outgoing: UUID?
        var reply: UUID?
        var actualSend = false
        var linkedReply = false
    }

    @Environment(\.dismiss) private var dismiss
    @State private var input = Input()
    @State private var consent: RelationshipOutcome.ReviewConsent?
    @State private var review: RelationshipOutcome.Review?
    @State private var record: RelationshipOutcome.Record?
    let source: OutcomeReviewSource
    let isCurrent: (Date) -> Bool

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
                    TextField("原本想達成什麼？", text: $input.goal)
                        .accessibilityIdentifier("outcomeGoal")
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
                        .disabled(input.goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } header: {
                    Text("你看到的對話")
                } footer: {
                    Text("關閉畫面或結束整理對話後，這份回顧就會清除。")
                }

                if let record {
                    Section("已確認的結果") {
                        Text(label(for: record.outcome))
                            .font(.headline)
                        LabeledContent("原本的目標", value: record.goal)
                            .privacySensitive()
                        Text("這份結果只反映你觀察到的回覆。")
                            .foregroundStyle(.secondary)
                    }
                } else if let review {
                    Section("溝通結果") {
                        switch review {
                        case .unknown:
                            Text("目前無法判定。需要確認已送出的訊息和對應的後續回覆。")
                                .accessibilityIdentifier("outcomeUnknown")
                        case let .needsConfirmation(pending):
                            Text("依你觀察，這次對話有達成原本的目標嗎？")
                            Button(label(for: .achieved)) { confirm(pending, as: .achieved) }
                                .accessibilityIdentifier("confirmGoalAchieved")
                            Button(label(for: .notAchieved)) { confirm(pending, as: .notAchieved) }
                            Button(label(for: .ambiguous)) { confirm(pending, as: .ambiguous) }
                        }
                    }
                }
            }
            .navigationTitle("回顧溝通結果")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .onChange(of: input) {
                consent = nil
                review = nil
                record = nil
            }
        }
    }

    private func evaluate() {
        let now = Date()
        guard isCurrent(now) else { dismiss(); return }
        let grant = RelationshipOutcome.ReviewConsent(scope: source.scope, grantedAt: now, expiresAt: source.expiresAt)
        consent = grant
        record = nil
        let (outgoing, replies) = observations()
        review = RelationshipOutcome.evaluate(scope: source.scope, goal: input.goal, outgoing: outgoing, replies: replies, consent: grant, at: now)
    }

    private func confirm(_ pending: RelationshipOutcome.Pending, as label: RelationshipOutcome.GoalOutcome) {
        let now = Date()
        guard isCurrent(now) else { dismiss(); return }
        let (outgoing, replies) = observations()
        record = RelationshipOutcome.confirm(pending, as: label, outgoing: outgoing, replies: replies, consent: consent, at: now)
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
