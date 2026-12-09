import SwiftUI

struct LocalSessionView: View {
    private enum Overlap: String, CaseIterable, Identifiable {
        case separate = "另存一段"
        case newer = "接在後面"
        case older = "接在前面"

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
                Section("整理對話") {
                    LabeledContent("到期時間", value: session.expiresAt.formatted(date: .omitted, time: .standard))
                    if let sessionScope {
                        LabeledContent("對話代碼", value: sessionScope.conversationID.uuidString)
                    }
                    TextField("貼上對話，每行一則訊息", text: $input, axis: .vertical)
                        .accessibilityIdentifier("sessionInput")
                    if !current.segments.isEmpty {
                        Picker("和上一段的重疊方式", selection: $overlap) {
                            ForEach(Overlap.allCases) { Text($0.rawValue).tag($0) }
                        }
                        if overlap != .separate {
                            Stepper("重疊 \(overlapCount) 行", value: $overlapCount, in: 1...max(current.segments.last?.lines.count ?? 1, 1))
                        }
                    }
                    Button(overlap == .separate ? "新增對話段落" : "確認重疊並加入", action: append)
                        .accessibilityIdentifier("addSessionSegment")
                        .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("結束並清除對話內容", role: .destructive, action: stop)
                        .accessibilityIdentifier("stopLocalSession")
                }

                ForEach(Array(current.segments.enumerated()), id: \.element.id) { index, segment in
                    Section {
                        ForEach(segment.lines) { line in
                            Button {
                                if refresh(at: Date()) {
                                    correction = Correction(id: line.id, version: current.version, text: line.text, speaker: line.speaker)
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(Self.speakerLabel(line.speaker))
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    Text(line.text).foregroundStyle(.primary)
                                }
                            }
                            .privacySensitive()
                        }
                        if let sessionScope {
                            Button("回顧溝通結果") {
                                guard refresh(at: Date()), self.current?.version == current.version else { return }
                                outcomeReview = OutcomeReviewSource(scope: sessionScope, version: current.version,
                                                                    segment: segment, expiresAt: session.expiresAt)
                            }
                            .accessibilityIdentifier("reviewSessionOutcome")
                        }
                    } header: {
                        Text("第 \(index + 1) 段").accessibilityIdentifier("sessionSegment\(index)")
                    }
                }
            } else {
                Section {
                    Button("開始整理新對話") { start() }
                        .accessibilityIdentifier("startLocalSession")
                    if let selectedScope {
                        Button("整理目前選取的對話") { start(for: selectedScope) }
                            .accessibilityIdentifier("startScopedSession")
                    }
                } footer: {
                    Text("只貼上你選取的訊息。內容最多在這部裝置保留五分鐘。")
                }
            }
            if !status.isEmpty { Text(status) }
        }
        .navigationTitle("對話整理")
        .navigationBarTitleDisplayMode(.inline)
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

    private static func speakerLabel(_ speaker: ContextSpeaker) -> LocalizedStringKey {
        switch speaker {
        case .unknown: "未指定說話者"
        case .me: "我"
        case .other: "對方"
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
            status = "無法開始整理對話，請再試一次。"
        }
    }

    private func append() {
        let now = Date()
        guard refresh(at: now), var active = session else { return }
        guard input.utf8.count <= 32_768 else {
            status = "每段文字最多可用 32,768 位元組。"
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
            status = "每段請保留 1–200 行訊息。"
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
            status = "重疊的內容不相符。請確認行數，或另存一段。"
        } catch {
            status = "無法加入這段文字，請確認對話整理是否到期，以及訊息行數是否超過上限。"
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
            status = "未能儲存修改，請重新開啟訊息後再試。"
        }
    }

    private func refresh(at now: Date) -> Bool {
        guard var active = session else { return false }
        guard let next = active.view(at: now) else {
            stop()
            status = "對話整理已結束。"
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
                    TextField("訊息", text: $correction.text, axis: .vertical)
                    Picker("說話者", selection: $correction.speaker) {
                        Text(LocalSessionView.speakerLabel(.unknown)).tag(ContextSpeaker.unknown)
                        Text(LocalSessionView.speakerLabel(.me)).tag(ContextSpeaker.me)
                        Text(LocalSessionView.speakerLabel(.other)).tag(ContextSpeaker.other)
                    }
                }
                .navigationTitle("編輯訊息")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("儲存") {
                            save(correction)
                            dismiss()
                        }
                    }
                }
            }
        }
    }
}
