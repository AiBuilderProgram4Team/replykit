import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
struct ModelReplyWorkspace: View {
    private struct Approval: Identifiable {
        let id = UUID()
        let snapshot: ManualSnapshot
        let authorization: OpenRouterAuthorization
    }

    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("localMemoryOwner") private var localMemoryOwner = ""
    @State private var snapshot: ManualSnapshot?
    @State private var accountAvailable = false
    @State private var approval: Approval?
    @State private var canShare = false
    @State private var requestID: UUID?
    @State private var generation: Task<Void, Never>?
    @State private var drafts: [OfflineReply] = []
    @State private var selection: Int?
    @State private var status: String?
    @State private var copied = false
    @State private var eligiblePeople: [LocalPerson] = []
    @State private var historyPersonID: UUID?
    private let store = SnapshotStore.appGroupStore()
    private let credentialStore = OpenRouterCredentialStore()

    private var usesSyntheticTransport: Bool {
        #if DEBUG && targetEnvironment(simulator)
        ProcessInfo.processInfo.arguments.contains("--synthetic-openrouter-reply-flow")
        #else
        false
        #endif
    }

    private var client: OpenRouterReplyClient {
        #if DEBUG && targetEnvironment(simulator)
        if usesSyntheticTransport {
            return OpenRouterReplyClient(transport: Self.syntheticTransport)
        }
        #endif
        return OpenRouterReplyClient()
    }

    var body: some View {
        Form {
            Section("這次的對話片段") {
                if let snapshot {
                    Text(snapshot.previewText).privacySensitive()
                    Text("有效至 \(snapshot.expiresAt.formatted(date: .omitted, time: .standard))")
                        .foregroundStyle(.secondary)
                    Button("撤銷這段脈絡", role: .destructive, action: revokeContext)
                        .accessibilityIdentifier("revokeModelContext")
                } else {
                    Text("請回到助理確認要使用的對話片段。")
                }
                if usesSyntheticTransport {
                    Text("合成模型回覆（測試）")
                        .accessibilityIdentifier("modelReplyFixtureNotice")
                }
            }
            Section("OpenRouter → Azure") {
                if !accountAvailable {
                    NavigationLink("設定 OpenRouter 金鑰") { OpenRouterSettingsView() }
                }
                if requestID != nil {
                    ProgressView("正在檢查路線並生成回覆")
                    Button("取消生成", action: cancel)
                        .accessibilityIdentifier("cancelModelGeneration")
                } else {
                    Button("預覽送出的片段", action: prepareApproval)
                        .disabled(snapshot == nil || !accountAvailable)
                        .accessibilityIdentifier("reviewModelShare")
                }
                if let status {
                    Text(status).accessibilityIdentifier("modelReplyStatus")
                }
            }
            if !drafts.isEmpty {
                Section("選一則回覆") {
                    ForEach(drafts.indices, id: \.self) { index in
                        draftButton(drafts[index], index: index)
                    }
                    if !eligiblePeople.isEmpty {
                        Picker("儲存複製紀錄", selection: $historyPersonID) {
                            Text("不儲存").tag(nil as UUID?)
                            ForEach(eligiblePeople) { person in
                                Text("\(person.name) · \(person.id.uuidString.prefix(8))").tag(Optional(person.id))
                            }
                        }
                        .privacySensitive()
                        .accessibilityIdentifier("copyReplyHistoryPerson")
                    }
                    Button("複製選中的回覆", action: copy)
                        .disabled(selection == nil || requestID != nil)
                        .accessibilityIdentifier("copyModelReply")
                    if copied {
                        Text("已複製。切回原對話，確認收件對象後再貼上。")
                            .accessibilityIdentifier("modelReplyCopied")
                    }
                    Button("清除模型回覆", action: clearDrafts)
                        .disabled(requestID != nil)
                }
            }
        }
        .navigationTitle("AI 回覆")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: reload)
        .onDisappear(perform: cancel)
        .onChange(of: scenePhase) {
            if scenePhase == .active { reload() } else { cancel() }
        }
        .onReceive(NotificationCenter.default.publisher(for: SnapshotStore.modelScopeDidChange)) { _ in
            cancel()
            Task { @MainActor in reload() }
        }
        .task(id: snapshot?.expiresAt) {
            guard let expiresAt = snapshot?.expiresAt else { return }
            do { try await Task.sleep(for: .seconds(max(0, expiresAt.timeIntervalSinceNow))) }
            catch { return }
            cancel()
            reload()
        }
        .sheet(item: $approval) { attempt in
            NavigationStack {
                Form {
                    Section("將送往 OpenRouter，由 Azure 處理") {
                        Text(attempt.snapshot.text)
                            .textSelection(.enabled)
                            .privacySensitive()
                            .accessibilityIdentifier("modelShareExcerpt")
                        Text("這次請求的估算上限為 US$0.01，依你的 OpenRouter 帳號實際用量計費。")
                    }
                    Toggle("確認這段可分享，且不含帳密、財務、健康等敏感資訊", isOn: $canShare)
                        .accessibilityIdentifier("modelShareAttestation")
                    Button("同意並生成一次") { start(attempt) }
                        .disabled(!canShare)
                        .accessibilityIdentifier("approveModelShare")
                }
                .navigationTitle("確認送出片段")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消", action: cancel).accessibilityIdentifier("cancelModelShare")
                    }
                }
            }
        }
    }

    private func draftButton(_ draft: OfflineReply, index: Int) -> some View {
        Button {
            selection = index
            copied = false
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Label("\(index + 1). \(draft.strategy)", systemImage: selection == index ? "checkmark.circle.fill" : "circle")
                    .font(.headline)
                Text(draft.text)
                    .privacySensitive()
                Text(draft.tradeoff).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selection == index ? .isSelected : [])
        .accessibilityIdentifier("modelReplyCandidate\(index + 1)")
    }

    private func reload() {
        let now = Date()
        let previousRevision = snapshot?.revision
        snapshot = try? store?.read(at: now)
        if previousRevision != snapshot?.revision { historyPersonID = nil }
        eligiblePeople = loadEligiblePeople(at: now)
        if !eligiblePeople.contains(where: { $0.id == historyPersonID }) { historyPersonID = nil }
        accountAvailable = (try? credentialStore.authorization()) != nil
        if accountAvailable, let snapshot {
            drafts = (try? store?.modelReplies(for: snapshot, at: now)) ?? []
        } else {
            drafts = []
        }
        selection = nil
        copied = false
    }

    private func prepareApproval() {
        reload()
        guard let snapshot, let authorization = try? credentialStore.authorization() else { return }
        guard snapshot.text.utf8.count <= OpenRouterReplyClient.maxContextBytes else {
            status = "片段太長，請回助理縮短後再確認。"
            return
        }
        canShare = false
        approval = Approval(snapshot: snapshot, authorization: authorization)
    }

    private func current(_ attempt: Approval) -> Bool {
        scenePhase == .active
            && (try? store?.read(at: Date())) == attempt.snapshot
            && (try? credentialStore.authorization()) == attempt.authorization
    }

    private func start(_ attempt: Approval) {
        guard canShare, approval?.id == attempt.id, requestID == nil else { return }
        approval = nil
        canShare = false
        guard current(attempt) else {
            status = "片段或金鑰已變更，請重新確認。"
            reload()
            return
        }
        requestID = attempt.id
        status = nil
        let provider = client
        generation = Task {
            defer {
                if requestID == attempt.id {
                    requestID = nil
                    generation = nil
                }
            }
            do {
                let generated = try await provider.reply(to: attempt.snapshot.text, key: attempt.authorization.key) {
                    await MainActor.run { requestID == attempt.id && current(attempt) }
                }
                try Task.checkCancellation()
                guard requestID == attempt.id, current(attempt), let store else {
                    reload()
                    return
                }
                try store.saveModelReplies(generated, for: attempt.snapshot, at: Date())
                reload()
            } catch is CancellationError {
                return
            } catch {
                if requestID == attempt.id {
                    reload()
                    status = "模型回覆未完成。請確認片段仍有效，以及金鑰、額度與 OpenRouter 路線狀態。"
                }
            }
        }
    }

    private func copy() {
        let now = Date()
        guard let snapshot, let selection, drafts.indices.contains(selection), let store,
              (try? credentialStore.authorization()) != nil,
              (try? store.read(at: now)) == snapshot,
              (try? store.modelReplies(for: snapshot, at: now)) == drafts else {
            reload()
            return
        }
        UIPasteboard.general.setItems(
            [[UTType.plainText.identifier: drafts[selection].text]],
            options: [.localOnly: true, .expirationDate: snapshot.expiresAt]
        )
        copied = true
        if let person = eligiblePeople.first(where: { $0.id == historyPersonID }) {
            do {
                guard let memory = try LocalMemoryPersistence.open() else { throw LocalPreferenceStore.StoreError.inactiveConsent }
                try memory.saveCopiedReply(UUID(), text: drafts[selection].text, for: person, at: now)
                status = "已複製，並儲存到 \(person.name) 的本機紀錄。"
            } catch {
                status = "文字已複製。本機紀錄未儲存，請檢查對象的記憶授權。"
            }
        }
    }

    private func loadEligiblePeople(at now: Date) -> [LocalPerson] {
        guard let ownerID = UUID(uuidString: localMemoryOwner),
              let memory = try? LocalMemoryPersistence.open() else { return [] }
        return (try? memory.people(ownerID: ownerID).filter {
            $0.savesCopies && (try? memory.personConsent(for: $0, at: now)) != nil
        }) ?? []
    }

    private func cancel() {
        approval = nil
        canShare = false
        requestID = nil
        generation?.cancel()
        generation = nil
    }

    private func clearDrafts() {
        do {
            try store?.clearModelReplies()
            reload()
        } catch {
            status = "無法清除模型回覆，請重試。"
        }
    }

    private func revokeContext() {
        cancel()
        do {
            try store?.revoke()
            reload()
            status = "已撤銷這段對話。"
        } catch {
            reload()
            status = "無法撤銷暫存，請再試一次。"
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    private nonisolated static func syntheticTransport(_ request: URLRequest, _ limit: Int) async throws -> Data {
        let data: Data
        switch request.url?.path {
        case "/api/v1/key":
            data = Data(#"{"data":{"is_management_key":false,"is_provisioning_key":false,"limit":1,"limit_remaining":1}}"#.utf8)
        case "/api/v1/endpoints/zdr":
            data = Data(#"{"data":[{"name":"Azure | openai/gpt-5.4-mini-20260317","model_id":"openai/gpt-5.4-mini","provider_name":"Azure","tag":"azure","status":0,"safety_retention":false,"context_length":400000,"max_completion_tokens":128000,"supported_parameters":["max_tokens","response_format","structured_outputs","reasoning"],"pricing":{"prompt":"0.00000075","completion":"0.0000045"}}]}"#.utf8)
        case "/api/v1/chat/completions":
            let answer = #"{"candidates":[{"strategy":"先確認","text":"SYNTHETIC: I’ll confirm and get back to you.","tradeoff":"先保留確認時間。"},{"strategy":"詢問細節","text":"SYNTHETIC: What else should I confirm?","tradeoff":"需要多一輪對話。"}]}"#
            data = try JSONSerialization.data(withJSONObject: [
                "model": "openai/gpt-5.4-mini-20260317", "provider": "Azure",
                "usage": ["is_byok": false, "cost": 0.001, "prompt_tokens": 100, "completion_tokens": 100],
                "choices": [["finish_reason": "stop", "message": ["role": "assistant", "content": answer]]],
            ])
        default:
            throw URLError(.unsupportedURL)
        }
        guard data.count <= limit else { throw URLError(.dataLengthExceedsMaximum) }
        return data
    }
    #endif
}
