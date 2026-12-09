import SwiftUI

struct LocalSessionView: View {
    private enum Overlap: String, CaseIterable, Identifiable {
        case separate = "Keep separate"
        case newer = "Newer lines"
        case older = "Older lines"

        var id: Self { self }
    }

    private struct Correction: Identifiable {
        let id: UUID
        let version: Int
        var text: String
        var speaker: ContextSpeaker
    }

    @AppStorage("localMemoryOwner") private var ownerID = ""
    @AppStorage("localMemoryConversation") private var conversationID = ""
    @Environment(\.scenePhase) private var scenePhase
    @State private var session: CaptureSession?
    @State private var input = ""
    @State private var overlap: Overlap = .separate
    @State private var overlapCount = 1
    @State private var correction: Correction?
    @State private var status = ""
    @State private var current: CaptureSession.View?
    @State private var sessionScope: PreferenceScope?
    @State private var outcomeReview: OutcomeReviewSource?

    private var selectedScope: PreferenceScope? {
        guard let owner = UUID(uuidString: ownerID), let conversation = UUID(uuidString: conversationID) else { return nil }
        return PreferenceScope(ownerID: owner, conversationID: conversation)
    }

    var body: some View {
        Form {
            if let current, let session {
                Section("Manual collection") {
                    LabeledContent("Expires", value: session.expiresAt.formatted(date: .omitted, time: .standard))
                    if let sessionScope {
                        LabeledContent("Conversation", value: sessionScope.conversationID.uuidString)
                    }
                    TextField("One message per line", text: $input, axis: .vertical)
                        .accessibilityIdentifier("sessionInput")
                    if !current.segments.isEmpty {
                        Picker("Overlap with last segment", selection: $overlap) {
                            ForEach(Overlap.allCases) { Text($0.rawValue).tag($0) }
                        }
                        if overlap != .separate {
                            Stepper("Matching lines \(overlapCount)", value: $overlapCount, in: 1...max(current.segments.last?.lines.count ?? 1, 1))
                        }
                    }
                    Button(overlap == .separate ? "Add separate segment" : "Confirm overlap and add", action: append)
                        .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Stop and discard session", role: .destructive, action: stop)
                }

                ForEach(Array(current.segments.enumerated()), id: \.element.id) { index, segment in
                    Section {
                        ForEach(segment.lines) { line in
                            Button {
                                if refresh(at: Date()) {
                                    correction = Correction(id: line.id, version: current.version, text: line.text, speaker: line.speaker)
                                }
                            } label: {
                                LabeledContent(line.speaker.rawValue, value: line.text)
                            }
                            .privacySensitive()
                        }
                        if let sessionScope {
                            Button("Review outcome") {
                                guard refresh(at: Date()), self.current?.version == current.version else { return }
                                outcomeReview = OutcomeReviewSource(scope: sessionScope, version: current.version,
                                                                    segment: segment, expiresAt: session.expiresAt)
                            }
                        }
                    } header: {
                        Text("Segment \(index + 1)").accessibilityIdentifier("sessionSegment\(index)")
                    }
                }
            } else {
                Section {
                    Text("Add only messages you select. Session text expires in five minutes.")
                    Button("Start local session") { start() }
                    if let selectedScope {
                        Button("Start session for selected conversation") { start(for: selectedScope) }
                    }
                }
            }
            if !status.isEmpty { Text(status) }
        }
        .navigationTitle("Local session")
        .task(id: session?.id) {
            while !Task.isCancelled, refresh(at: Date()) {
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
            }
        }
        .onChange(of: scenePhase) {
            if scenePhase == .active { _ = refresh(at: Date()) }
            else { outcomeReview = nil }
        }
        .onChange(of: selectedScope) {
            if let sessionScope, sessionScope != selectedScope { stop() }
        }
        .sheet(item: $correction) { current in
            CorrectionForm(correction: current, save: applyCorrection)
        }
        .sheet(item: $outcomeReview) { source in
            OutcomeReviewView(source: source) { now in
                refresh(at: now) && selectedScope == source.scope && current?.version == source.version
            }
        }
    }

    private func start(for scope: PreferenceScope? = nil) {
        let now = Date()
        do {
            session = try CaptureSession(conversationID: scope?.conversationID ?? UUID(), startedAt: now,
                                         expiresAt: now.addingTimeInterval(CaptureSession.maximumLeaseSeconds))
            sessionScope = scope
            status = ""
            _ = refresh(at: now)
        } catch {
            status = "Could not start session."
        }
    }

    private func append() {
        let now = Date()
        guard refresh(at: now), var active = session else { return }
        guard input.utf8.count <= 32_768 else {
            status = "Use at most 32,768 bytes per segment."
            return
        }
        let source = UUID()
        let lines = input.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let messages = lines.enumerated().map { order, text in
            ContextMessage(id: UUID(), speaker: .unknown, text: text, order: order, sourceRef: "manual:\(source.uuidString):\(order)", bounds: .null)
        }
        guard let observation = ContextSnapshot(
            conversationID: active.conversationID, sessionID: active.id, version: active.version, draftVersion: 0,
            observedAt: now, messages: messages, draft: ""
        ) else {
            status = "Use 1–200 selected lines."
            return
        }
        let alignment = overlap == .separate ? nil : CaptureSession.ConfirmedOverlap(
            expectedVersion: active.version, count: overlapCount, direction: overlap == .older ? .older : .newer
        )
        do {
            try active.append(observation, confirming: alignment, at: now)
            session = active
            _ = refresh(at: now)
            input = ""
            overlap = .separate
            overlapCount = 1
            status = ""
        } catch CaptureSession.Failure.invalidOverlap {
            status = "Those lines did not match. Check the overlap or keep the segment separate."
        } catch {
            status = "Could not add the segment. Check the session expiry and line limits."
        }
    }

    private func applyCorrection(_ change: Correction) {
        let now = Date()
        guard refresh(at: now), var active = session else { return }
        do {
            try active.correct(message: change.id, text: change.text, speaker: change.speaker, expectedVersion: change.version, at: now)
            session = active
            _ = refresh(at: now)
            status = ""
        } catch {
            status = "Could not apply that correction. Reopen the line to edit it."
        }
    }

    private func refresh(at now: Date) -> Bool {
        guard var active = session else { return false }
        guard let next = active.view(at: now) else {
            stop()
            status = "Session ended."
            return false
        }
        if current != next { current = next }
        return true
    }

    private func stop() {
        session = nil
        sessionScope = nil
        outcomeReview = nil
        current = nil
        input = ""
        correction = nil
        overlap = .separate
        overlapCount = 1
        status = ""
    }

    private struct CorrectionForm: View {
        @Environment(\.dismiss) private var dismiss
        @State var correction: Correction
        let save: (Correction) -> Void

        var body: some View {
            NavigationStack {
                Form {
                    TextField("Message", text: $correction.text, axis: .vertical)
                    Picker("Speaker", selection: $correction.speaker) {
                        Text("Unknown").tag(ContextSpeaker.unknown)
                        Text("Self").tag(ContextSpeaker.me)
                        Text("Other").tag(ContextSpeaker.other)
                    }
                }
                .navigationTitle("Correct line")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            save(correction)
                            dismiss()
                        }
                    }
                }
            }
        }
    }
}
