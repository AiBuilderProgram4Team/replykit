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
                Section("Observed exchange") {
                    TextField("Original goal", text: $input.goal)
                    Picker("Outgoing line", selection: selectedOutgoing) {
                        Text("Choose a sent line").tag(UUID?.none)
                        ForEach(source.segment.lines.filter { $0.speaker == .me }) { line in
                            Text(line.text).tag(Optional(line.id))
                        }
                    }
                    if input.outgoing != nil {
                        Toggle("I observed that this line was sent", isOn: $input.actualSend)
                    }
                    Picker("Later reply", selection: selectedReply) {
                        Text("No reply observed").tag(UUID?.none)
                        ForEach(source.segment.lines.filter { $0.speaker == .other }) { line in
                            Text(line.text).tag(Optional(line.id))
                        }
                    }
                    if input.outgoing != nil && input.reply != nil {
                        Toggle("I observed this was a reply to that line", isOn: $input.linkedReply)
                    }
                    Button("Review this exchange", action: evaluate)
                        .disabled(input.goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Text("This review is available until it is closed or the Session ends.")
                }

                if let record {
                    Section("Confirmed outcome") {
                        LabeledContent("Goal", value: record.goal)
                        Text(label(for: record.outcome))
                        Text("The observed reply does not explain why the outcome occurred.")
                    }
                } else if let review {
                    Section("Outcome") {
                        switch review {
                        case .unknown:
                            Text("Outcome unknown. A matching sent line and later reply are required.")
                        case let .needsConfirmation(pending):
                            Text("How did the observed exchange match your goal?")
                            ForEach([RelationshipOutcome.GoalOutcome.achieved, .notAchieved, .ambiguous], id: \.self) { result in
                                Button(label(for: result)) { confirm(pending, as: result) }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Review outcome")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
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

    private func label(for outcome: RelationshipOutcome.GoalOutcome) -> String {
        switch outcome {
        case .achieved: "Goal achieved"
        case .notAchieved: "Goal not achieved"
        case .ambiguous: "Ambiguous"
        }
    }
}
