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

    @Environment(\.scenePhase) private var scenePhase
    @State private var session: CaptureSession?
    @State private var input = ""
    @State private var overlap: Overlap = .separate
    @State private var overlapCount = 1
    @State private var correction: Correction?
    @State private var status = ""

    private var current: CaptureSession.View? {
        var active = session
        return active?.view(at: Date())
    }

    var body: some View {
        Form {
            if let current, let session {
                Section("Manual collection") {
                    LabeledContent("Expires", value: session.expiresAt.formatted(date: .omitted, time: .standard))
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
                                correction = Correction(id: line.id, version: current.version, text: line.text, speaker: line.speaker)
                            } label: {
                                LabeledContent(line.speaker.rawValue, value: line.text)
                            }
                            .privacySensitive()
                        }
                    } header: {
                        Text("Segment \(index + 1)").accessibilityIdentifier("sessionSegment\(index)")
                    }
                }
            } else {
                Section {
                    Text("Add only messages you select. Session text expires in five minutes.")
                    Button("Start local session", action: start)
                }
            }
            if !status.isEmpty { Text(status) }
        }
        .navigationTitle("Local session")
        .task(id: session?.expiresAt) {
            guard let expiry = session?.expiresAt else { return }
            do { try await Task.sleep(for: .seconds(max(expiry.timeIntervalSinceNow, 0))) }
            catch { return }
            stop()
            status = "Session expired."
        }
        .onChange(of: scenePhase) {
            if scenePhase == .active, let session, Date() >= session.expiresAt {
                stop()
                status = "Session expired."
            }
        }
        .sheet(item: $correction) { current in
            CorrectionForm(correction: current, save: applyCorrection)
        }
    }

    private func start() {
        let now = Date()
        do {
            session = try CaptureSession(conversationID: UUID(), startedAt: now, expiresAt: now.addingTimeInterval(CaptureSession.maximumLeaseSeconds))
            status = ""
        } catch {
            status = "Could not start session."
        }
    }

    private func append() {
        guard var active = session, input.utf8.count <= 32_768 else {
            status = "Use at most 32,768 bytes per segment."
            return
        }
        let source = UUID()
        let lines = input.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let messages = lines.enumerated().map { order, text in
            ContextMessage(id: UUID(), speaker: .unknown, text: text, order: order, sourceRef: "manual:\(source.uuidString):\(order)", bounds: .null)
        }
        let now = Date()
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
        guard var active = session else { return }
        do {
            try active.correct(message: change.id, text: change.text, speaker: change.speaker, expectedVersion: change.version, at: Date())
            session = active
            status = ""
        } catch {
            status = "Could not apply that correction. Reopen the line to edit it."
        }
    }

    private func stop() {
        session = nil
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
