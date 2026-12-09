import SwiftUI
import UIKit
import UniformTypeIdentifiers

@main
struct SpikeApp: App {
    var body: some Scene {
        WindowGroup {
            ManualContextView()
        }
    }
}

private struct ManualContextView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isStagingText: Bool
    #if DEBUG && targetEnvironment(simulator)
    private let modelReplyDemo = ModelReplyDemo(environment: ProcessInfo.processInfo.environment)
    #endif
    @State private var input = ""
    @State private var practice = ""
    @State private var expiresAt: Date?
    @State private var status: ContextStatus = .empty
    @State private var assistance = OfflineAssistance()
    @State private var canRequestAssistance = false
    @State private var suggestionCopied = false
    @State private var selectedReply: ReplyOption?
    @State private var showsGuide = false
    #if DEBUG
    @State private var replyDuration: Duration?
    #endif
    private let store = SnapshotStore.appGroupStore()
    private let privacyPolicyURL = PrivacyPolicyLink.url(
        from: Bundle.main.object(forInfoDictionaryKey: "CommunicationPrivacyPolicyURL") as? String
    )

    private enum ReplyOption {
        case primary
        case alternate
    }

    private enum ContextStatus {
        case empty, ready, revoked, copied
        case invalidText, stageFailed, revokeFailed, copyFailed, storageUnavailable, readFailed

        var message: String {
            switch self {
            case .empty: "尚未暫存對話。"
            case .ready: "對話已就緒，最多保留 5 分鐘。"
            case .revoked: "已撤銷這段對話。"
            case .copied: "已複製對話。請確認收件對象後再貼上。"
            case .invalidText: "請輸入對話文字。上限為 8,192 位元組。"
            case .stageFailed: "無法暫存對話，請再試一次。"
            case .revokeFailed: "無法撤銷暫存，請再試一次。"
            case .copyFailed: "無法複製對話。"
            case .storageUnavailable: "暫時無法共享對話，鍵盤仍可正常輸入。"
            case .readFailed: "無法讀取暫存對話。"
            }
        }
    }

    private var containsUnconfirmedText: Bool {
        !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canUseStagedContext: Bool { canRequestAssistance && !containsUnconfirmedText }

    private var workspaceTint: Color {
        colorScheme == .dark ? Color(red: 0.26, green: 0.66, blue: 0.63)
            : Color(red: 0.06, green: 0.38, blue: 0.39)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    header
                    contextPanel
                    assistancePanel
                    localTools
                }
                .frame(maxWidth: 640)
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(uiColor: .systemGroupedBackground))
            .tint(workspaceTint)
            .navigationTitle("ReplyKit")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $showsGuide) { guide }
            .onChange(of: scenePhase, initial: true) {
                if scenePhase == .active {
                    refresh()
                } else {
                    assistance = OfflineAssistance()
                    selectedReply = nil
                    suggestionCopied = false
                }
            }
            .onChange(of: input) { invalidateAssistanceAfterEdit() }
            .onChange(of: practice) { invalidateAssistanceAfterEdit() }
            .task(id: expiresAt) {
                guard let expiresAt else { return }
                let delay = max(0, expiresAt.timeIntervalSinceNow)
                do {
                    try await Task.sleep(for: .seconds(delay))
                } catch {
                    return
                }
                refresh()
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("ReplyKit")
                    .font(.largeTitle.weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("workspaceTitle")
                Spacer(minLength: 12)
                Button {
                    showsGuide = true
                } label: {
                    Image(systemName: "questionmark.circle")
                        .font(.title2)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("使用指南")
                .accessibilityIdentifier("workspaceHelp")
            }
            Text("貼上對話，找到合適的回覆。")
                .font(.title3.weight(.medium))
                .foregroundStyle(Color(red: 0.79, green: 0.91, blue: 0.94))
        }
        .foregroundStyle(.white)
        .padding(20)
        .background {
            RoundedRectangle(cornerRadius: 24)
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.07, green: 0.13, blue: 0.22),
                                 Color(red: 0.11, green: 0.25, blue: 0.30)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        }
    }

    private var contextPanel: some View {
        panel {
            heading("貼入對話", icon: "text.bubble")
            Text("只貼需要參考的片段，對話會在本機暫存最多 5 分鐘。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            ZStack(alignment: .topLeading) {
                TextEditor(text: $input)
                    .focused($isStagingText)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 112)
                    .padding(6)
                    .accessibilityLabel("要暫存的對話")
                    .accessibilityIdentifier("contextInput")
                if input.isEmpty {
                    Text("在這裡貼上或輸入對話")
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 14)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .background(Color(uiColor: .systemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))

            Button(action: stage) {
                Label("確認這段對話", systemImage: "arrow.right")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!containsUnconfirmedText || store == nil)
            .accessibilityIdentifier("stageContext")

            Text(expiresAt != nil && containsUnconfirmedText ? "輸入的新片段尚未確認。" : status.message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("contextStatus")
            if expiresAt != nil {
                let layout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                    : AnyLayout(HStackLayout(spacing: 18))
                layout {
                    Button(action: copy) {
                        Text("複製已確認的原文")
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                        .disabled(!canUseStagedContext)
                        .accessibilityIdentifier("copyStagedText")
                    Button(role: .destructive, action: revoke) {
                        Text("撤銷暫存")
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("revokeContext")
                }
                .buttonStyle(.borderless)
                .font(.subheadline)
            }
        }
    }

    private var assistancePanel: some View {
        panel {
            heading("回覆工作台", icon: "sparkles")
            if !canUseStagedContext {
                Text(containsUnconfirmedText ? "確認輸入的對話後再繼續。"
                    : "確認對話後，就能比較回覆、理解情境或檢查草稿。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            let layout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8))
                : AnyLayout(HStackLayout(spacing: 8))
            layout {
                actionButton(.reply, title: "擬回覆", icon: "arrowshape.turn.up.left")
                actionButton(.understand, title: "理解對話", icon: "text.magnifyingglass")
                actionButton(.review, title: "檢查草稿", icon: "checkmark.bubble")
            }

            switch assistance.state {
            case let .result(suggestion):
                switch suggestion.answer {
                case let .reply(primary, alternate):
                    Text("比較兩種回覆，再選一則複製。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    replyCard(primary, option: .primary)
                    replyCard(alternate, option: .alternate)
                case let .understand(fact, unknown):
                    LabeledContent("已觀察", value: fact)
                        .accessibilityIdentifier("offlineSuggestion")
                    LabeledContent("仍不確定", value: unknown)
                case let .review(guidance):
                    Text(guidance)
                        .accessibilityIdentifier("offlineSuggestion")
                }
                Text("貼上前請確認收件對象。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button(action: copySuggestion) {
                    Label(suggestion.action == .reply ? "複製選中的回覆" : "複製建議", systemImage: "doc.on.doc")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(suggestion.action == .reply && selectedReply == nil)
                .accessibilityIdentifier("copySuggestion")
                if suggestionCopied {
                    Label("已複製，可手動貼上。", systemImage: "checkmark.circle")
                        .font(.footnote)
                        .accessibilityIdentifier("suggestionCopied")
                }
                Button("取消建議") {
                    assistance.cancel()
                    selectedReply = nil
                    suggestionCopied = false
                }
                .font(.subheadline)
                .accessibilityIdentifier("cancelSuggestion")
                #if DEBUG
                if suggestion.action == .reply, let replyDuration {
                    Text("本機建議耗時 \(replyDuration.formatted(.units(allowed: [.milliseconds], fractionalPart: .show(length: 2))))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("localReplyDuration")
                }
                #endif
            case .cancelled:
                Text("已取消建議。")
                    .font(.subheadline)
            case .contextChanged:
                Text("對話已變更，請重新選擇操作。")
                    .font(.subheadline)
            case .idle:
                EmptyView()
            }
        }
    }

    private func actionButton(_ action: AssistanceAction, title: String, icon: String) -> some View {
        Button {
            request(action)
        } label: {
            VStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.title3)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 54)
        }
        .buttonStyle(.bordered)
        .disabled(!canUseStagedContext)
        .accessibilityIdentifier("suggestion" + action.rawValue)
    }

    private func replyCard(_ reply: OfflineReply, option: ReplyOption) -> some View {
        let isSelected = selectedReply == option
        return Button {
            selectedReply = option
            suggestionCopied = false
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(reply.strategy).font(.headline)
                    Spacer(minLength: 8)
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isSelected ? workspaceTint : Color.secondary)
                        .accessibilityHidden(true)
                }
                Text(reply.text).font(.body)
                Text(reply.tradeoff)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Color(uiColor: .systemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(isSelected ? workspaceTint : Color.clear, lineWidth: 2)
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(option == .primary ? "primaryReply" : "alternateReply")
    }

    private var localTools: some View {
        panel {
            heading("本機工具", icon: "iphone")
            NavigationLink {
                LocalSessionView()
                    .toolbar(.visible, for: .navigationBar)
            } label: {
                Label("對話整理", systemImage: "bubble.left.and.bubble.right")
            }
            .accessibilityIdentifier("localSession")

            NavigationLink {
                LocalMemoryView()
                    .toolbar(.visible, for: .navigationBar)
            } label: {
                Label("本機記憶", systemImage: "lock")
            }
            .accessibilityIdentifier("localMemory")

            #if DEBUG && targetEnvironment(simulator)
            if let modelReplyDemo {
                NavigationLink {
                    ModelReplyDemoView(demo: modelReplyDemo)
                        .toolbar(.visible, for: .navigationBar)
                } label: {
                    Label("模型回覆展示", systemImage: "flask")
                }
                .accessibilityIdentifier("modelReplyDemo")
            }
            #endif

            if let privacyPolicyURL {
                Link(destination: privacyPolicyURL) {
                    Label("隱私權政策", systemImage: "hand.raised")
                }
                .accessibilityIdentifier("privacyPolicy")
            }
        }
    }

    private var guide: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("開始使用 ReplyKit")
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("workspaceHelpTitle")
                    guideStep("貼入對話", "把需要參考的片段貼到首頁，再按確認。", icon: "text.bubble")
                    guideStep("即時擷取尚未開放", "可在首頁貼入對話，或在「對話整理」匯入截圖。", icon: "rectangle.dashed")
                    guideStep("選擇要做的事", "你可以擬回覆、理解對話，或檢查草稿。", icon: "sparkles")
                    guideStep("複製並貼上", "比較兩個回覆，選中一則後複製。貼上前請確認收件對象。", icon: "doc.on.doc")
                    Divider()
                    guideStep("使用 ReplyKit 鍵盤", "到 iPhone 的「設定 → 一般 → 鍵盤 → 鍵盤」，加入 ReplyKit，再用地球鍵切換。", icon: "keyboard")
                    TextField("在這裡練習輸入", text: $practice)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("practiceMessage")
                }
                .frame(maxWidth: 540, alignment: .leading)
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("使用指南")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showsGuide = false }
                        .accessibilityIdentifier("closeWorkspaceHelp")
                }
            }
        }
    }

    private func guideStep(_ title: String, _ description: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(title, systemImage: icon).font(.headline)
            Text(description).font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func heading(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.title3.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
    }

    private func panel<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14, content: content)
            .padding(17)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
    }

    private func stage() {
        guard let store else { return }
        do {
            try store.stage(input, at: Date())
            input = ""
            isStagingText = false
            refresh()
        } catch SnapshotStore.StagingError.invalidText {
            status = .invalidText
        } catch {
            status = .stageFailed
        }
    }

    private func revoke() {
        guard let store else { return }
        do {
            try store.revoke()
            input = ""
            isStagingText = false
            expiresAt = nil
            status = .revoked
            updateAssistance(snapshot: nil)
        } catch {
            status = .revokeFailed
        }
    }

    private func copy() {
        guard canUseStagedContext, let store else { return }
        do {
            guard let snapshot = try store.read(at: Date()) else {
                refresh()
                return
            }
            UIPasteboard.general.setItems(
                [[UTType.plainText.identifier: snapshot.text]],
                options: [.localOnly: true, .expirationDate: snapshot.expiresAt]
            )
            status = .copied
        } catch {
            status = .copyFailed
        }
    }

    private func request(_ action: AssistanceAction) {
        guard canUseStagedContext else { return }
        selectedReply = nil
        suggestionCopied = false
        #if DEBUG
        let start = ContinuousClock.now
        #endif
        let snapshot = try? store?.read(at: Date())
        assistance.request(
            action,
            snapshot: snapshot,
            at: Date(),
            language: .traditionalChinese,
            replyLanguage: OfflineResponseLanguage.forReply(to: snapshot?.text ?? "")
        )
        updateAssistance(snapshot: snapshot)
        #if DEBUG
        replyDuration = action == .reply ? start.duration(to: .now) : nil
        #endif
    }

    private func copySuggestion() {
        guard canUseStagedContext else { return }
        let snapshot = try? store?.read(at: Date())
        guard let suggestion = assistance.copy(snapshot: snapshot, at: Date()) else {
            updateAssistance(snapshot: snapshot)
            return
        }
        let text: String
        if case let .reply(primary, alternate) = suggestion.answer {
            guard let selectedReply else { return }
            text = selectedReply == .primary ? primary.text : alternate.text
        } else {
            text = suggestion.text
        }
        UIPasteboard.general.setItems(
            [[UTType.plainText.identifier: text]],
            options: [.localOnly: true, .expirationDate: suggestion.expiresAt]
        )
        suggestionCopied = true
    }

    private func invalidateAssistanceAfterEdit() {
        if case .result = assistance.state {
            assistance.cancel()
            selectedReply = nil
            suggestionCopied = false
        }
    }

    private func updateAssistance(snapshot: ManualSnapshot?) {
        let now = Date()
        canRequestAssistance = OfflineAssistance.canRequest(snapshot: snapshot, at: now)
        assistance.recheck(snapshot: snapshot, at: now)
    }

    private func refresh() {
        guard let store else {
            status = .storageUnavailable
            updateAssistance(snapshot: nil)
            return
        }
        do {
            let snapshot = try store.read(at: Date())
            expiresAt = snapshot?.expiresAt
            updateAssistance(snapshot: snapshot)
            if snapshot == nil {
                try store.revoke()
                if status != .revoked { status = .empty }
            } else {
                status = .ready
            }
        } catch {
            expiresAt = nil
            status = .readFailed
            updateAssistance(snapshot: nil)
        }
    }
}
