import SwiftUI
import UIKit
import UniformTypeIdentifiers
#if DEBUG && !targetEnvironment(simulator)
import Network
#endif

@main
struct SpikeApp: App {
    var body: some Scene {
        WindowGroup {
            ReplyKitWorkspace()
                #if DEBUG && !targetEnvironment(simulator)
                .task { await probeManagedTestGateway() }
                #endif
        }
    }

    #if DEBUG && !targetEnvironment(simulator)
    private func probeManagedTestGateway() async {
        guard let host = ProcessInfo.processInfo.environment["REPLYKIT_MANAGED_LAN_PROBE"],
              let address = IPv4Address(host) else { return }
        let bytes = Array(address.rawValue)
        guard bytes[0] == 10 || (bytes[0] == 192 && bytes[1] == 168)
                || (bytes[0] == 172 && (16...31).contains(bytes[1])) else { return }
        let connection = NWConnection(host: .ipv4(address), port: 8766, using: .tcp)
        connection.start(queue: .global(qos: .utility))
        defer { connection.cancel() }
        try? await Task.sleep(for: .seconds(10))
    }
    #endif
}

private struct ReplyKitWorkspace: View {
    private enum Section: Hashable { case agent, people, skills, settings }

    @Environment(\.colorScheme) private var colorScheme
    @State private var selection = Section.agent
    @State private var showsGuide = false
    @State private var practice = ""

    var body: some View {
        TabView(selection: $selection) {
            ManualContextView(isCurrent: selection == .agent, practice: practice) { showsGuide = true }
                .tabItem { Label("助理", systemImage: "bubble.left.and.bubble.right") }
                .tag(Section.agent)
            NavigationStack {
                PeopleWorkspaceView()
            }
            .tabItem { Label("對象", systemImage: "person.2") }
            .tag(Section.people)
            NavigationStack {
                WorkspaceSkillsView()
            }
            .tabItem { Label("技能", systemImage: "square.grid.2x2") }
            .tag(Section.skills)
            NavigationStack {
                WorkspaceSettingsView { showsGuide = true }
            }
            .tabItem { Label("設定", systemImage: "slider.horizontal.3") }
            .tag(Section.settings)
        }
        .tint(WorkspacePalette(colorScheme).accent)
        .sheet(isPresented: $showsGuide) {
            WorkspaceGuide(practice: $practice) { showsGuide = false }
        }
    }
}

private struct WorkspacePalette {
    let dark: Bool

    init(_ scheme: ColorScheme) { dark = scheme == .dark }

    var accent: Color {
        dark ? Color(red: 0.49, green: 0.87, blue: 0.78) : Color(red: 0.06, green: 0.39, blue: 0.35)
    }

    var canvas: Color {
        dark ? Color(white: 0.075) : Color(white: 0.966)
    }

    var surface: Color {
        dark ? Color(white: 0.10) : .white
    }
}

private struct PeopleWorkspaceView: View {
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(LocalMemoryView.selectedConversationKey) private var selectedConversationID = ""

    var body: some View {
        let palette = WorkspacePalette(colorScheme)
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("開啟本機對話，檢視該對話的偏好、目標與記憶授權。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if let selectedConversation = UUID(uuidString: selectedConversationID) {
                    NavigationLink {
                        LocalMemoryView()
                    } label: {
                        personRow("上次開啟的對話", detail: String(selectedConversation.uuidString.prefix(8)), icon: "person.fill")
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("workspacePeopleRecent")
                    Divider()
                }
                NavigationLink {
                    LocalMemoryView()
                } label: {
                    personRow("管理本機對話", detail: "新增對話或使用既有代碼", icon: "bubble.left.and.bubble.right")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("workspacePeopleManage")
                Divider()
            }
            .frame(maxWidth: 560, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .background(palette.canvas)
        .navigationTitle("對象")
    }

    private func personRow(_ title: String, detail: String, icon: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.tint)
                .frame(width: 44, height: 44)
                .background(WorkspacePalette(colorScheme).accent.opacity(0.12), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .frame(minHeight: 56)
        .contentShape(Rectangle())
    }
}

private struct WorkspaceSkillsView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded: AssistanceAction?

    var body: some View {
        let palette = WorkspacePalette(colorScheme)
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("在助理的回覆工作台使用這些本機操作。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 18)
                Divider()
                ForEach(AssistanceAction.allCases, id: \.self) { action in
                    skill(for: action)
                        .padding(.vertical, 8)
                    Divider()
                }
            }
            .frame(maxWidth: 560, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .background(palette.canvas)
        .navigationTitle("技能")
    }

    private func skill(for action: AssistanceAction) -> some View {
        let tool = WorkspaceTool(action)
        let isExpanded = expanded == action
        return VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                    expanded = isExpanded ? nil : action
                }
            } label: {
                HStack(spacing: 10) {
                    Label(tool.title, systemImage: tool.icon).font(.headline)
                    Spacer(minLength: 8)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "已展開" : "已收合")
            .accessibilityIdentifier("workspaceSkill" + action.rawValue)
            if isExpanded {
                Text(tool.detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("workspaceSkill" + action.rawValue + "Detail")
            }
        }
    }
}

private struct WorkspaceTool {
    let title: String
    let icon: String
    let detail: String

    init(_ action: AssistanceAction) {
        switch action {
        case .reply:
            (title, icon, detail) = ("擬回覆", "arrowshape.turn.up.left", "比較兩種回覆策略，再選擇要手動複製的文字。")
        case .understand:
            (title, icon, detail) = ("理解對話", "text.magnifyingglass", "分開顯示脈絡中已觀察到的線索與仍不確定的部分。")
        case .review:
            (title, icon, detail) = ("檢查草稿", "checkmark.bubble", "貼上前先確認草稿和目前對話的收件對象。")
        }
    }
}

private struct WorkspaceSettingsView: View {
    let openGuide: () -> Void
    private let privacyPolicyURL = PrivacyPolicyLink.url(
        from: Bundle.main.object(forInfoDictionaryKey: "CommunicationPrivacyPolicyURL") as? String
    )
    #if DEBUG && targetEnvironment(simulator)
    @Environment(\.scenePhase) private var scenePhase
    @State private var selfHostCheck = SelfHostCheck.idle
    private let modelReplyDemo = ModelReplyDemo(environment: ProcessInfo.processInfo.environment)

    private enum SelfHostCheck {
        case idle
        case checking(UUID)
        case reachable
        case unavailable

        var requestID: UUID? {
            if case let .checking(id) = self { return id }
            return nil
        }

        var message: String {
            switch self {
            case .idle: "尚未檢查"
            case .checking: "檢查中"
            case .reachable: "閘道可連線"
            case .unavailable: "閘道無法連線"
            }
        }
    }
    #endif

    var body: some View {
        Form {
            Section("模型與連線") {
                LabeledContent("本機", value: "本機離線")
                    .accessibilityIdentifier("workspaceInferenceMode")
                Text("回覆、解析與草稿評估使用本機規則。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                #if DEBUG && targetEnvironment(simulator)
                LabeledContent("自架", value: selfHostCheck.message)
                    .accessibilityLabel("自架")
                    .accessibilityValue(selfHostCheck.message)
                    .accessibilityIdentifier("workspaceSelfHostedStatus")
                Button {
                    selfHostCheck = .checking(UUID())
                } label: {
                    Label("檢查本機閘道", systemImage: "network")
                }
                .accessibilityIdentifier("workspaceSelfHostedCheck")
                .disabled(selfHostCheck.requestID != nil)
                Text("Simulator 使用空白請求檢查 127.0.0.1:8765 的閘道狀態。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                #else
                LabeledContent("自架", value: "尚未啟用")
                    .accessibilityLabel("自架")
                    .accessibilityValue("尚未啟用")
                    .accessibilityIdentifier("workspaceSelfHostedStatus")
                #endif
                LabeledContent("代管", value: "尚未開通")
                    .accessibilityLabel("代管")
                    .accessibilityValue("尚未開通")
                    .accessibilityIdentifier("workspaceManagedStatus")
                Text("代管需要 ReplyKit 帳號與已開通的服務。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                NavigationLink("OpenRouter 自備金鑰") { OpenRouterSettingsView() }
                    .accessibilityIdentifier("workspaceOpenRouterSettings")
                #if DEBUG && targetEnvironment(simulator)
                if let modelReplyDemo {
                    NavigationLink {
                        ModelReplyDemoView(demo: modelReplyDemo)
                    } label: {
                        Label("模型回覆展示（合成資料）", systemImage: "flask")
                    }
                    .accessibilityIdentifier("workspaceModelReplyDemo")
                }
                #endif
            }
            Section("隱私") {
                LabeledContent("脈絡來源", value: "手動貼入或匯入")
                LabeledContent("對話暫存", value: "最多 5 分鐘")
                NavigationLink {
                    LocalMemoryView()
                } label: {
                    Label("本機記憶與資料管理", systemImage: "lock")
                }
                if let privacyPolicyURL {
                    Link(destination: privacyPolicyURL) {
                        Label("隱私權政策", systemImage: "hand.raised")
                    }
                }
            }
            Section("支援") {
                Button(action: openGuide) { Label("使用指南", systemImage: "questionmark.circle") }
                    .accessibilityIdentifier("workspaceSettingsGuide")
            }
        }
        .navigationTitle("設定")
        #if DEBUG && targetEnvironment(simulator)
        .task(id: selfHostCheck.requestID) { [requestID = selfHostCheck.requestID] in
            guard let requestID else { return }
            let reachable = (try? await SelfHostedGatewayHealth.check()) == true
            guard selfHostCheck.requestID == requestID, !Task.isCancelled else { return }
            selfHostCheck = reachable ? .reachable : .unavailable
        }
        .onDisappear { selfHostCheck = .idle }
        .onChange(of: scenePhase) {
            if scenePhase != .active { selfHostCheck = .idle }
        }
        #endif
    }
}

private struct ManualContextView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isStagingText: Bool
    let isCurrent: Bool
    let practice: String
    let openGuide: () -> Void
    @State private var input = ""
    @State private var pendingPaste: String?
    @State private var pasteRequestID: UUID?
    @State private var expiresAt: Date?
    @State private var contextPreview: String?
    @State private var status: ContextStatus = .empty
    @State private var assistance = OfflineAssistance()
    @State private var canRequestAssistance = false
    @State private var suggestionCopied = false
    @State private var selectedReply: ReplyOption?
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

        var number: Int { self == .primary ? 1 : 2 }
    }

    private enum ContextStatus {
        case empty, ready, expired, revoked, copied
        case invalidText, stageFailed, revokeFailed, copyFailed, storageUnavailable, readFailed

        var message: String {
            switch self {
            case .empty: "尚未暫存對話。"
            case .ready: "對話已就緒，最多保留 5 分鐘。"
            case .expired: "這段對話已到期，請重新確認片段。"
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

    private var contextStatusMessage: String {
        if containsUnconfirmedText {
            switch status {
            case .empty, .ready, .expired, .revoked, .copied:
                return "請核對文字後再確認。"
            default:
                break
            }
        }
        return status.message
    }

    private var palette: WorkspacePalette { WorkspacePalette(colorScheme) }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 18) {
                        header
                        if canUseStagedContext {
                            Label("回到聊天 App，切換到 ReplyKit 鍵盤。選好回覆後複製並貼上。", systemImage: "keyboard")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityIdentifier("workspaceKeyboardNextStep")
                            Button {
                                request(.reply)
                                scroll.scrollTo("replyWorkbench", anchor: .top)
                            } label: {
                                Label("選擇並複製回覆", systemImage: "doc.on.doc")
                                    .frame(minHeight: 44)
                            }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("workspaceReplyHandoff")
                            NavigationLink {
                                ModelReplyWorkspace()
                                    .toolbar(.visible, for: .navigationBar)
                                    .toolbar(.hidden, for: .tabBar)
                            } label: {
                                Label("AI 回覆", systemImage: "sparkles")
                                    .frame(minHeight: 44)
                            }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("workspaceModelReply")
                        }
                        contextPanel
                        assistancePanel.id("replyWorkbench")
                        localTools
                    }
                    .frame(maxWidth: 640)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity)
                }
                .onDisappear { discardPendingPaste() }
            }
            .scrollDismissesKeyboard(.interactively)
            .background(palette.canvas)
            .navigationTitle("ReplyKit")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)
            .alert("取代目前草稿？", isPresented: Binding(
                get: { pendingPaste != nil },
                set: { if !$0 { pendingPaste = nil } }
            ), presenting: pendingPaste) { text in
                Button("取代草稿") { _ = adoptConversation(text) }
                Button("取消", role: .cancel) {}
            } message: { _ in
                Text("剪貼簿的文字會取代尚未確認的內容。")
            }
            .onAppear { if isCurrent { refresh() } }
            .onChange(of: scenePhase, initial: true) {
                if scenePhase == .active {
                    refresh()
                } else {
                    discardPendingPaste()
                    clearAssistance()
                }
            }
            .onChange(of: isCurrent) {
                if isCurrent {
                    refresh()
                } else {
                    discardPendingPaste()
                    isStagingText = false
                    clearAssistance()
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
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "bubble.left.and.bubble.right.fill")
                .font(.headline)
                .foregroundStyle(palette.accent)
                .padding(10)
                .background(palette.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)
            Text("ReplyKit")
                .font(.title2.weight(.bold))
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("workspaceTitle")
            Spacer(minLength: 8)
            Button(action: openGuide) {
                Image(systemName: "questionmark.circle")
                    .font(.title2)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("使用指南")
            .accessibilityIdentifier("workspaceHelp")
        }
    }

    private var contextPanel: some View {
        panel {
            heading("加入對話", icon: "text.bubble")
            let pasteLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(spacing: 12))
            pasteLayout {
                Text("貼上聊天紀錄")
                    .font(.subheadline.weight(.medium))
                    .accessibilityHidden(true)
                Spacer(minLength: 0)
                PasteButton(supportedContentTypes: [.text]) { providers in
                    guard let provider = providers.first else { return }
                    loadPastedConversation(provider)
                }
                .labelStyle(.titleAndIcon)
                .accessibilityLabel("貼上聊天紀錄")
                .accessibilityIdentifier("workspacePasteConversation")
            }
            NavigationLink {
                LocalSessionView(replacesDraft: containsUnconfirmedText, useForReply: adoptConversation)
                    .toolbar(.visible, for: .navigationBar)
                    .toolbar(.hidden, for: .tabBar)
            } label: {
                Label("匯入聊天截圖", systemImage: "photo")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("localSession")
            Text("只保留要參考的片段。確認後，會在裝置上暫存最多 5 分鐘。")
                .font(.footnote)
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
            .background(palette.canvas, in: RoundedRectangle(cornerRadius: 14))

            Button(action: stage) {
                Label("確認這段對話", systemImage: "arrow.right")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!containsUnconfirmedText || store == nil)
            .accessibilityIdentifier("stageContext")

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: canUseStagedContext ? "checkmark.circle.fill" : "circle.dashed")
                    .accessibilityHidden(true)
                Text(contextStatusMessage)
                    .accessibilityIdentifier("contextStatus")
            }
            .font(.footnote)
            .foregroundStyle(canUseStagedContext ? palette.accent : .secondary)
            if canUseStagedContext, let contextPreview, let expiresAt {
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("已確認片段", value: contextPreview)
                        .accessibilityIdentifier("workspaceContextExcerpt")
                    Text("有效至 \(expiresAt.formatted(date: .omitted, time: .standard))")
                        .accessibilityIdentifier("workspaceContextExpiry")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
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
                ForEach(AssistanceAction.allCases, id: \.self) { action in
                    actionButton(action)
                }
            }

            switch assistance.state {
            case let .result(suggestion):
                switch suggestion.answer {
                case let .reply(primary, alternate):
                    if let contextPreview {
                        Text("目前片段：\(contextPreview)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Text("選擇你要複製的回覆。若從鍵盤回來，請選相同編號。")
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
                    Label("已複製。切回原對話，確認收件對象後再貼上。", systemImage: "checkmark.circle")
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

    private func actionButton(_ action: AssistanceAction) -> some View {
        let tool = WorkspaceTool(action)
        let isSelected: Bool
        if case let .result(suggestion) = assistance.state {
            isSelected = suggestion.action == action
        } else {
            isSelected = false
        }
        return Button {
            request(action)
        } label: {
            Label(tool.title, systemImage: tool.icon)
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
                .multilineTextAlignment(.center)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isSelected ? palette.accent : .primary)
        .background(palette.canvas, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(isSelected ? palette.accent : .clear) }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .disabled(!canUseStagedContext)
        .opacity(canUseStagedContext ? 1 : 0.55)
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
                    Text("\(option.number). \(reply.strategy)").font(.headline)
                    Spacer(minLength: 8)
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isSelected ? palette.accent : Color.secondary)
                        .accessibilityHidden(true)
                }
                Text(reply.text).font(.body)
                Text(reply.tradeoff)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(palette.canvas, in: RoundedRectangle(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(isSelected ? palette.accent : Color.clear, lineWidth: 2)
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
                LocalMemoryView()
                    .toolbar(.visible, for: .navigationBar)
                    .toolbar(.hidden, for: .tabBar)
            } label: {
                Label("本機記憶", systemImage: "lock")
            }
            .accessibilityIdentifier("localMemory")

            if let privacyPolicyURL {
                Link(destination: privacyPolicyURL) {
                    Label("隱私權政策", systemImage: "hand.raised")
                }
                .accessibilityIdentifier("privacyPolicy")
            }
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
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 12))
    }

    private func loadPastedConversation(_ provider: NSItemProvider) {
        let requestID = UUID()
        pasteRequestID = requestID
        provider.loadObject(ofClass: NSString.self) { object, _ in
            let text = object as? String
            Task { @MainActor in
                guard pasteRequestID == requestID, scenePhase == .active, isCurrent else { return }
                pasteRequestID = nil
                guard let text, ManualSnapshot(text: text, createdAt: Date()).containsValidText else {
                    status = .invalidText
                    return
                }
                if containsUnconfirmedText {
                    pendingPaste = text
                } else {
                    _ = adoptConversation(text)
                }
            }
        }
    }

    private func discardPendingPaste() {
        pasteRequestID = nil
        pendingPaste = nil
    }

    private func adoptConversation(_ text: String) -> Bool {
        guard ManualSnapshot(text: text, createdAt: Date()).containsValidText else {
            status = .invalidText
            return false
        }
        guard let store else {
            status = .storageUnavailable
            return false
        }
        do {
            try store.revoke()
            input = text
            isStagingText = false
            expiresAt = nil
            contextPreview = nil
            canRequestAssistance = false
            status = .empty
            clearAssistance()
            return true
        } catch {
            status = .revokeFailed
            return false
        }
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
            contextPreview = nil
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

    private func clearAssistance() {
        assistance = OfflineAssistance()
        selectedReply = nil
        suggestionCopied = false
    }

    private func updateAssistance(snapshot: ManualSnapshot?) {
        let now = Date()
        canRequestAssistance = OfflineAssistance.canRequest(snapshot: snapshot, at: now)
        assistance.recheck(snapshot: snapshot, at: now)
    }

    private func refresh() {
        guard let store else {
            contextPreview = nil
            status = .storageUnavailable
            updateAssistance(snapshot: nil)
            return
        }
        do {
            let now = Date()
            let expired = expiresAt.map { $0 <= now } ?? false
            let snapshot = try store.read(at: now)
            expiresAt = snapshot?.expiresAt
            contextPreview = snapshot?.previewText
            updateAssistance(snapshot: snapshot)
            if snapshot == nil {
                try store.revoke()
                if expired { status = .expired }
                if status != .revoked && status != .expired { status = .empty }
            } else {
                status = .ready
            }
        } catch {
            expiresAt = nil
            contextPreview = nil
            status = .readFailed
            updateAssistance(snapshot: nil)
        }
    }
}

private struct WorkspaceGuide: View {
    @Binding var practice: String
    let close: () -> Void

    var body: some View {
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
                    guideStep("複製並貼上", "在聊天 App 切到 ReplyKit 鍵盤，選一則並點「複製回覆」。核對收件對象，再手動貼上。若複製失敗，可到助理複製同一則。", icon: "doc.on.doc")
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
                    Button("完成", action: close)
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
}
