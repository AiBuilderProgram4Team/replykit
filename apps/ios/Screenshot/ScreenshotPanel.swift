import SwiftUI

struct ScreenshotPanel: View {
    @ObservedObject var model: ScreenshotPanelModel
    let copy: (String, Date) -> Bool
    let cancel: () -> Void
    let reloadAfterRenewal: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var isEditing: Bool
    @StateObject private var sharePeople = ScreenshotPeopleMemory()
    @State private var memoryTask: Task<Void, Never>?
    @State private var savedMemoryRevision: UUID?
    @State private var showsPeopleSave = false
    #if DEBUG
    @State private var showsCloudSettings = false
    @State private var showsManagedUsage = false
    @State private var sameConversationConfirmed = false
    @State private var managedMemorySelection: ScreenshotPeopleMemory.Selection?
    @AppStorage("managedScreenshotReplyLanguage") private var replyLanguage: ManagedScreenshotSession.ReplyLanguage = .traditionalChinese
    #endif

    var body: some View {
        workspace
            .onChange(of: model.excerpt) { clearMemorySelection() }
            .onChange(of: sharePeople.selected) { isEditing = false }
            .onDisappear { clearMemorySelection() }
    }

    @ViewBuilder
    private var workspace: some View {
        #if DEBUG
        panel
            .onChange(of: model.managedConversation?.id) { saveManagedMemory() }
            .sheet(isPresented: $showsCloudSettings) {
                ScreenshotCloudSettings(model: model)
                    .presentationDetents([.large])
                    .presentationCompactAdaptation(.none)
            }
            .sheet(isPresented: $showsManagedUsage) {
                ScreenshotManagedUsage {
                    showsManagedUsage = false
                    sameConversationConfirmed = false
                    clearMemorySelection()
                    reloadAfterRenewal()
                }
                .presentationDetents([.large])
                .presentationCompactAdaptation(.none)
            }
            .sheet(item: Binding(
                get: { model.cloudApproval },
                set: { if $0 == nil { model.cancelCloudApproval() } }
            )) { approval in
                ScreenshotCloudReview(approval: approval, confirm: model.approveCloudRequest, cancel: model.cancelCloudApproval)
                    .presentationDetents([.large])
                    .presentationCompactAdaptation(.none)
            }
        #else
        panel
        #endif
    }

    @ViewBuilder
    private var panel: some View {
        switch model.phase {
        case .closed:
            Color(uiColor: .systemBackground)
        default:
            VStack(spacing: 0) {
                header
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        #if DEBUG
                        if model.prefersManagedPath && model.managedReviewAuthorization == nil && !usesManagedWorkspace {
                            Label("代管 AI 目前未連線。可從「代管用量」重新開啟場次，或先用本機工具。", systemImage: "cloud.slash")
                                .font(.footnote).foregroundStyle(.secondary)
                                .accessibilityIdentifier("screenshotManagedUnavailable")
                        }
                        #endif
                        if let memoryNotice = sharePeople.notice {
                            Text(memoryNotice).font(.footnote).foregroundStyle(.secondary)
                                .privacySensitive()
                                .accessibilityIdentifier("screenshotPeopleMemoryStatus")
                        }
                        content
                        if let notice = model.notice {
                            Text(notice).font(.footnote).foregroundStyle(.secondary)
                                .accessibilityIdentifier("screenshotNotice")
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 18)
                    .frame(maxWidth: 560)
                    .frame(maxWidth: .infinity, alignment: .top)
                }
                .scrollDismissesKeyboard(.interactively)
                if case .ready = model.phase, !usesManagedWorkspace, model.mode == .ask, hasDiscussionModel,
                   model.discussion.turns.count < ScreenshotDiscussion.maxQuestions {
                    Divider()
                    questionControls
                        .padding(.horizontal, 20)
                        .padding(.vertical, 8)
                        .frame(maxWidth: 560)
                        .frame(maxWidth: .infinity)
                        .background(Color(uiColor: .systemBackground))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .systemGroupedBackground))
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("截圖助理").font(.headline).accessibilityAddTraits(.isHeader)
                Label(usesImageInput ? "雲端讀圖" : "本機辨識", systemImage: usesImageInput ? "cloud" : "lock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if isEditing {
                Button { isEditing = false } label: {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("完成編輯")
                .accessibilityIdentifier("screenshotFinishEditing")
            }
            #if DEBUG
            if model.prefersManagedPath {
                Button {
                    isEditing = false
                    showsManagedUsage = true
                } label: {
                    Image(systemName: "gauge.with.dots.needle.67percent")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("代管用量")
                .accessibilityIdentifier("screenshotManagedUsage")
                .disabled(model.isCloudBusy || model.isAsking)
            }
            if case .ready = model.phase, !usesManagedWorkspace, !model.prefersManagedPath, model.hasCloudCredential {
                Button(action: openCloudSettings) {
                    Image(systemName: "gearshape")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("OpenRouter 設定")
                .accessibilityIdentifier("screenshotCloudSettings")
                .disabled(model.isAsking || model.isStopping || model.isCloudBusy)
            }
            #endif
            Button(action: cancel) {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("關閉")
            .accessibilityIdentifier("screenshotCancel")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(Color(uiColor: .systemBackground))
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .loading:
            ProgressView("正在準備截圖…")
        case .review:
            #if DEBUG
            if let image = model.managedImage {
                managedImageReview(image)
            } else {
                reviewExcerpt
            }
            #else
            reviewExcerpt
            #endif
        case .ready:
            assistant
        case let .unavailable(message):
            Text(message).accessibilityIdentifier("screenshotImportError")
        case .expired:
            Text("這段對話已清除。請重新分享截圖。")
                .accessibilityIdentifier("screenshotExpired")
        case .closed:
            EmptyView()
        }
    }

    private var reviewExcerpt: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("核對截圖文字")
            if let transcript = model.transcript, transcript.sections.count > 1 {
                Picker("要分析的片段", selection: Binding(
                    get: { model.transcriptSection },
                    set: { if let index = $0 { model.selectTranscriptSection(index) } }
                )) {
                    Text("請選擇").tag(nil as Int?)
                    ForEach(transcript.sections.indices, id: \.self) { index in
                        let section = transcript.sections[index]
                        let preview = section.lines.first?.text.prefix(26) ?? ""
                        Text("片段 \(index + 1) · \(preview) · \(sourceLabel(section.source))").tag(Optional(index))
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("screenshotTranscriptSection")
            }
            if model.transcriptSection != nil { transcriptEditor }
        }
    }

    private func sourceLabel(_ source: ScreenshotTranscript.Source) -> String {
        "截圖 \(source.screenshot)/\(source.screenshotCount) · 區塊 \(source.section)/\(source.sectionCount)"
    }

    @ViewBuilder
    private var transcriptSource: some View {
        if let source = model.transcriptSource {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: sourceLabel(source))
                    .accessibilityIdentifier("screenshotTranscriptSource")
                Text(model.hasTranscriptEdits
                     ? "以你編輯的文字為準，來源標示是原始截圖。"
                     : "僅使用選定區塊，未包含截圖外的訊息。")
                    .accessibilityIdentifier("screenshotTranscriptCoverage")
                if source.uncertainLineCount > 0 {
                    Text("原始辨識有 \(source.uncertainLineCount) 行不確定。")
                }
            }
            .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var transcriptEditor: some View {
        VStack(alignment: .leading, spacing: 12) {
            transcriptSource
            Text("核對訊息與說話者標籤，刪掉時間或其他無關文字。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if model.canMapCurrentTranscript {
                Toggle("雙人對話，右側是我", isOn: Binding(
                    get: { model.rightSideIsMe }, set: { model.setRightSideIsMe($0) }
                ))
                .accessibilityIdentifier("screenshotTranscriptRightIsMe")
            }
            editor("截圖文字", text: $model.excerpt, id: "screenshotExcerpt", height: 148)
            ScreenshotPeoplePicker(memory: sharePeople)
            if model.excerpt.utf8.count > ManualSnapshot.maxTextBytes {
                Text("文字太長，請只留下這次要討論的訊息。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            #if DEBUG
            if let authorization = model.managedReviewAuthorization, authorization.inputScope != .confirmedImage {
                let canSend = authorization.inputScope.accepts(model.excerpt)
                if canSend {
                    if authorization.inputScope == .confirmedExcerpt { replyLanguagePicker }
                    Text(authorization.mode == .live
                         ? "確認後，ReplyKit 會把上方文字透過 OpenRouter 送給 Azure 的 GPT‑5.4 mini，一次準備四個分頁。"
                         : "確認後，ReplyKit 測試服務會用上方文字提供四個分頁的測試結果。")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if authorization.inputScope == .confirmedExcerpt {
                    Text("請保留要分享的文字，並將片段縮短至 2,048 UTF‑8 位元組以內。")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    Text("這個代管測試工作階段只接受測試聊天的截圖。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                confirmExcerptButton("確認並使用這段對話") {
                    let selection = sharePeople.captureSelection()
                    model.confirmManagedWorkspace(authorized: authorization, replyLanguage: replyLanguage)
                    let now = Date()
                    if let selection, case .ready = model.phase,
                       let excerpt = model.discussion.confirmedText(at: now),
                       let id = model.discussion.confirmedRevision(at: now),
                       archiveMemory(selection, excerpt: excerpt, revision: id) {
                        managedMemorySelection = selection
                    }
                }
                    .disabled(!canSend)
            } else {
                confirmExcerptButton("使用這段對話", action: confirmLocalMemory)
            }
            #else
            confirmExcerptButton("使用這段對話", action: confirmLocalMemory)
            #endif
        }
    }

    private func confirmLocalMemory() {
        let selection = sharePeople.captureSelection()
        model.confirm()
        let now = Date()
        guard let selection, case .ready = model.phase, let excerpt = model.discussion.confirmedText(at: now),
              let id = model.discussion.confirmedRevision(at: now),
              archiveMemory(selection, excerpt: excerpt, revision: id) else { return }
        organizeMemory(selection, excerpt: excerpt)
    }

    private func archiveMemory(_ selection: ScreenshotPeopleMemory.Selection, excerpt: String, revision: UUID) -> Bool {
        guard savedMemoryRevision != revision, sharePeople.saveConfirmed(selection, excerpt: excerpt, sourceID: revision)
        else { return false }
        savedMemoryRevision = revision
        showsPeopleSave = false
        return true
    }

    private func organizeMemory(_ selection: ScreenshotPeopleMemory.Selection, excerpt: String, summary: String? = nil) {
        memoryTask?.cancel()
        memoryTask = Task { await sharePeople.organize(for: selection, excerpt: excerpt, managedSummary: summary) }
    }

    private func clearMemorySelection() {
        memoryTask?.cancel()
        memoryTask = nil
        sharePeople.clear()
        showsPeopleSave = false
        #if DEBUG
        managedMemorySelection = nil
        #endif
    }

    private func confirmExcerptButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title) {
            isEditing = false
            action()
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(!model.canConfirm)
        .accessibilityIdentifier("screenshotConfirm")
    }

    private var assistant: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(usesImageInput ? "AI 從截圖讀到的訊息" : "已確認的片段")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(model.discussion.confirmedText(at: Date()) ?? (usesImageInput ? "已確認截圖" : ""))
                        .font(.subheadline)
                        .lineLimit(2)
                        .accessibilityIdentifier("screenshotConfirmedExcerpt")
                    transcriptSource
                }
                Spacer(minLength: 0)
                if !usesImageInput {
                    Button("編輯") {
                        clearMemorySelection()
                        model.editExcerpt()
                    }
                        .frame(minHeight: 44)
                        .accessibilityLabel("編輯截圖文字")
                        .accessibilityIdentifier("screenshotEditExcerpt")
                }
            }
            .padding(12)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))

            peopleSaveAfterAnalysis

            if typeSize.isAccessibilitySize {
                VStack(spacing: 6) {
                    modeRow([.reply, .understand])
                    modeRow([.review, .ask])
                }
            } else {
                modeRow(ScreenshotPanelModel.Mode.allCases)
            }

            selectedMode
        }
    }

    @ViewBuilder
    private var peopleSaveAfterAnalysis: some View {
        if sharePeople.canAdd, let revision = model.discussion.confirmedRevision(at: Date()), savedMemoryRevision != revision {
            DisclosureGroup(isExpanded: $showsPeopleSave) {
                VStack(alignment: .leading, spacing: 8) {
                    ScreenshotPeoplePicker(memory: sharePeople)
                    Button("儲存這次對話", action: saveCurrentConversation)
                        .buttonStyle(.bordered)
                        .disabled(sharePeople.selected == nil)
                        .accessibilityIdentifier("screenshotArchiveConversation")
                }
                .padding(.vertical, 8)
            } label: {
                Label("儲存到對象", systemImage: "person.crop.circle")
                    .accessibilityIdentifier("screenshotPeopleSaveOptions")
            }
        }
    }

    private func saveCurrentConversation() {
        let now = Date()
        guard let selection = sharePeople.captureSelection(), let excerpt = model.discussion.confirmedText(at: now),
              let revision = model.discussion.confirmedRevision(at: now),
              archiveMemory(selection, excerpt: excerpt, revision: revision) else { return }
        #if DEBUG
        let summary = model.activeManagedMode == .live ? model.managedConversation?.workspace.understanding.summary : nil
        #else
        let summary: String? = nil
        #endif
        organizeMemory(selection, excerpt: excerpt, summary: summary)
    }

    private var usesManagedWorkspace: Bool {
        #if DEBUG
        model.activeManagedMode != nil
        #else
        false
        #endif
    }

    private var usesImageInput: Bool {
        #if DEBUG
        model.managedImage != nil || model.isManagedImageResult
        #else
        false
        #endif
    }

    #if DEBUG
    private func saveManagedMemory() {
        guard let selection = managedMemorySelection, let conversation = model.managedConversation else { return }
        managedMemorySelection = nil
        if model.isManagedImageResult {
            guard let revision = model.discussion.confirmedRevision(at: Date()),
                  archiveMemory(selection, excerpt: conversation.excerpt, revision: revision) else { return }
        }
        let summary = model.activeManagedMode == .live ? conversation.workspace.understanding.summary : nil
        organizeMemory(selection, excerpt: conversation.excerpt, summary: summary)
    }

    private func managedImageReview(_ data: Data) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("確認要分析的截圖")
            if let image = UIImage(data: data) {
                ScreenshotPeoplePicker(memory: sharePeople)
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 380)
                    .accessibilityLabel("將分享的聊天截圖")
                    .accessibilityIdentifier("screenshotImagePreview")
                replyLanguagePicker
                Text(model.managedImageCount > 1
                     ? "確認後，ReplyKit 會將上方合併預覽中的 \(model.managedImageCount) 張截圖透過 OpenRouter 送給 Azure 的 GPT‑5.4 mini。"
                     : "確認後，ReplyKit 會將上方這張截圖透過 OpenRouter 送給 Azure 的 GPT‑5.4 mini。")
                    .font(.footnote).foregroundStyle(.secondary)
                if model.managedImageCount > 1 {
                    Toggle("確認這些截圖來自同一段對話", isOn: $sameConversationConfirmed)
                        .accessibilityIdentifier("screenshotConfirmSameConversation")
                }
                Button("確認並分析截圖") {
                    managedMemorySelection = sharePeople.captureSelection()
                    model.analyzeManagedImage(replyLanguage: replyLanguage, sameConversationConfirmed: sameConversationConfirmed)
                }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(model.isCloudBusy || (model.managedImageCount > 1 && !sameConversationConfirmed))
                    .accessibilityIdentifier("screenshotAnalyzeImage")
            } else {
                Text("無法預覽這張截圖。請重新分享。")
            }
        }
    }

    private var replyLanguagePicker: some View {
        Picker("AI 回覆語言", selection: $replyLanguage) {
            Text("繁體中文").tag(ManagedScreenshotSession.ReplyLanguage.traditionalChinese)
            Text("English").tag(ManagedScreenshotSession.ReplyLanguage.english)
            Text("跟隨對話語言").tag(ManagedScreenshotSession.ReplyLanguage.automatic)
        }
        .pickerStyle(.menu)
        .accessibilityIdentifier("screenshotReplyLanguage")
    }
    #endif

    @ViewBuilder
    private var selectedMode: some View {
        #if DEBUG
        if let mode = model.activeManagedMode {
            managedContent(mode)
        } else {
            localOrBYOKContent
        }
        #else
        localOrBYOKContent
        #endif
    }

    @ViewBuilder
    private var localOrBYOKContent: some View {
        switch model.mode {
        case .reply: replies
        case .understand: understanding
        case .review: draftReview
        case .ask: questions
        }
    }

    #if DEBUG
    @ViewBuilder
    private func managedContent(_ mode: ManagedScreenshotSession.Mode) -> some View {
        if let conversation = model.managedConversation {
            let workspace = conversation.workspace
            VStack(alignment: .leading, spacing: 12) {
                Text(mode == .live ? "GPT‑5.4 mini" : "ReplyKit 測試資料")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                switch model.mode {
                case .reply:
                    sectionTitle("可以這樣回")
                    ForEach(Array(model.cloudReplies.enumerated()), id: \.element.id) { index, reply in
                        replyCard(strategy: reply.strategy, text: reply.text, tradeoff: reply.tradeoff,
                                  possibleReaction: reply.possibleReaction,
                                  copyID: index == 0 ? "screenshotCopyCloudPrimary" : "screenshotCopyCloudOption\(index + 1)") {
                            model.copyCloudReply(reply, write: copy)
                        }
                    }
                case .understand:
                    if let interpretations = workspace.interpretations {
                        ForEach(Array(interpretations.enumerated()), id: \.offset) { _, interpretation in
                            VStack(alignment: .leading, spacing: 9) {
                                Text(verbatim: interpretation.title).font(.headline)
                                Text(verbatim: interpretation.reading)
                                detail("文字線索", text: interpretation.basis)
                                detail("還不確定", text: interpretation.uncertainty)
                            }
                            .padding(13)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                        }
                    } else {
                        detail("對話含義", text: workspace.understanding.summary)
                        detail("還不確定", text: workspace.understanding.uncertainty)
                    }
                case .review:
                    replyCard(strategy: "可直接使用的草稿", text: workspace.draft.text, tradeoff: workspace.draft.note,
                              copyID: "screenshotCopyManagedDraft") {
                        model.copyManagedDraft(write: copy)
                    }
                case .ask:
                    managedChat(conversation)
                }
            }
        } else if model.isCloudBusy {
            HStack {
                ProgressView(mode == .live ? "AI 正在準備四個分頁…" : "正在載入測試結果…")
                Spacer()
                Button("停止", action: model.stopCloudRequest).buttonStyle(.bordered)
            }
        } else {
            Text("這次沒有取得結果。可編輯並重新確認文字後再試。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func managedChat(_ conversation: ManagedScreenshotConversation) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if conversation.turns.isEmpty {
                detail("可以從這裡問起", text: conversation.workspace.followUp.question)
                Text(verbatim: conversation.workspace.followUp.answer)
                if conversation.supportsFollowUp {
                    Button("用這個問題") { model.question = conversation.workspace.followUp.question }
                        .buttonStyle(.bordered)
                        .disabled(model.isCloudBusy)
                }
            }
            ForEach(Array(conversation.turns.enumerated()), id: \.offset) { _, turn in
                Text(verbatim: turn.question)
                    .padding(12)
                    .background(Color.accentColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 14))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                Text(verbatim: turn.answer)
                    .padding(12)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if conversation.supportsFollowUp {
                if model.isCloudBusy {
                    HStack {
                        ProgressView("AI 正在回答…")
                        Spacer()
                        Button("停止", action: model.stopCloudRequest).buttonStyle(.bordered)
                    }
                }
                editor("問 AI 關於這段對話", text: $model.question, id: "screenshotManagedQuestion", height: 84)
                    .disabled(model.isCloudBusy)
                if !model.question.isEmpty && !model.isCloudBusy && !model.canAskManagedFollowUp {
                    Text(usesImageInput ? "請縮短問題。需要更少脈絡時，可以重新分享裁切的截圖。"
                         : "請縮短問題或編輯已確認的片段後再試。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Text(usesImageInput ? "送出時會附上 AI 從截圖讀到的文字、這個問題，以及可容納的上一輪問答。"
                     : "送出時會附上已確認的片段、這個問題，以及可容納的上一輪問答。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("送出問題") {
                    isEditing = false
                    model.sendManagedFollowUp()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canAskManagedFollowUp)
                .accessibilityIdentifier("screenshotManagedSendQuestion")
            }
        }
    }
    #endif

    private func modeRow(_ modes: [ScreenshotPanelModel.Mode]) -> some View {
        HStack(spacing: 6) {
            ForEach(modes, id: \.self) { mode in
                Button {
                    isEditing = false
                    model.mode = mode
                } label: {
                    Text(mode.rawValue)
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.plain)
                .foregroundStyle(model.mode == mode ? Color.accentColor : Color.primary)
                .background(
                    model.mode == mode ? Color.accentColor.opacity(0.13)
                        : Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 10)
                )
                .accessibilityAddTraits(model.mode == mode ? .isSelected : [])
                .accessibilityIdentifier(mode.accessibilityID)
            }
        }
    }

    private var replies: some View {
        VStack(alignment: .leading, spacing: 12) {
            #if DEBUG
            if !model.prefersManagedPath { cloudReplyTools }
            #endif
            sectionTitle("本機回覆建議")
            ForEach(Array(model.discussion.replies(at: Date()).enumerated()), id: \.element.id) { index, reply in
                replyCard(
                    strategy: reply.strategy, text: reply.text, tradeoff: reply.tradeoff,
                    copyID: index == 0 ? "screenshotCopyPrimary" : "screenshotCopyAlternate"
                ) {
                    model.copy(reply, write: copy)
                }
            }
            Text("關閉截圖預覽後，在原聊天室貼上回覆。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    #if DEBUG
    @ViewBuilder
    private var cloudReplyTools: some View {
        if model.isCloudBusy {
            HStack {
                ProgressView("OpenRouter 處理中…")
                Spacer()
                Button("停止", action: model.stopCloudRequest).buttonStyle(.bordered)
            }
        } else if model.hasCloudCredential {
            Button("用 OpenRouter 生成回覆", action: model.prepareCloudReply)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.isAsking || model.isStopping)
                .accessibilityIdentifier("screenshotPrepareCloudReply")
        } else {
            cloudSetupButton
        }

        if !model.cloudReplies.isEmpty {
            sectionTitle("OpenRouter 回覆")
            ForEach(Array(model.cloudReplies.enumerated()), id: \.element.id) { index, reply in
                replyCard(
                    strategy: reply.strategy, text: reply.text, tradeoff: reply.tradeoff,
                    copyID: index == 0 ? "screenshotCopyCloudPrimary" : "screenshotCopyCloudAlternate"
                ) {
                    model.copyCloudReply(reply, write: copy)
                }
            }
        }
    }

    private var cloudSetupButton: some View {
        Button(action: openCloudSettings) {
            Label("設定 OpenRouter", systemImage: "sparkles")
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .disabled(model.isAsking || model.isStopping || model.isCloudBusy)
        .accessibilityIdentifier("screenshotConfigureCloud")
    }

    private func openCloudSettings() {
        isEditing = false
        showsCloudSettings = true
    }
    #endif

    private func replyCard(strategy: String, text: String, tradeoff: String, possibleReaction: String? = nil,
                           copyID: String, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: strategy).font(.caption.weight(.semibold)).foregroundStyle(Color.accentColor)
            Text(verbatim: text).font(.body.weight(.semibold))
            if let possibleReaction {
                detail("對方可能的反應", text: possibleReaction)
            } else {
                Text(verbatim: tradeoff).font(.footnote).foregroundStyle(.secondary)
            }
            Button(action: action) {
                Label("複製並返回", systemImage: "document.on.document")
                    .frame(minHeight: 38)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("複製並返回，\(text)")
            .accessibilityIdentifier(copyID)
            if possibleReaction != nil {
                DisclosureGroup("回覆取捨") {
                    Text(verbatim: tradeoff).frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    @ViewBuilder
    private var understanding: some View {
        if case let .understand(fact, unknown)? = model.discussion.understanding(at: Date()) {
            VStack(alignment: .leading, spacing: 12) {
                sectionTitle("理解這段對話")
                detail("看得到的線索", text: fact)
                detail("還不確定", text: unknown)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("screenshotUnderstanding")
        }
    }

    private var draftReview: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("檢查草稿")
            Text("輸入一句想檢查的話，保留你的原意。")
                .font(.footnote).foregroundStyle(.secondary)
            editor("想檢查的草稿", text: $model.draft, id: "screenshotDraft", height: 102)
            Button("檢查語氣") {
                isEditing = false
                model.reviewDraft()
            }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!model.canReview)
                .accessibilityIdentifier("screenshotReviewDraft")

            if let tone = model.tone {
                VStack(alignment: .leading, spacing: 12) {
                    detail("建議", text: tone.advice)
                    detail("理由", text: tone.reason)
                    detail("取捨", text: tone.tradeoff)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("screenshotToneResult")
            }
        }
    }

    private var questions: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("追問這段對話")
            if !ScreenshotOnDeviceModel.isAvailable {
                Text("這部裝置目前無法使用 Apple 裝置端 AI。")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .accessibilityIdentifier("screenshotAskUnavailable")
            }
            #if DEBUG
            if !model.prefersManagedPath && !model.hasCloudCredential {
                cloudSetupButton
            }
            #endif
            if hasDiscussionModel {
                ForEach(model.discussion.turns) { turn in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: turn.question).font(.subheadline.weight(.semibold))
                        Text(verbatim: turn.response.answer)
                        if let draft = turn.response.replyDraft {
                            detail("可用的回覆草稿", text: draft)
                            Button("複製草稿並返回") { model.copyDraft(for: turn, write: copy) }
                                .buttonStyle(.bordered)
                        } else if turn.requestedDraft {
                            Text("這次沒有可複製的草稿。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .padding(13)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                }
                if model.discussion.turns.count < ScreenshotDiscussion.maxQuestions {
                    Toggle("附上回覆草稿", isOn: $model.includeDraft)
                        .font(.subheadline)
                        .disabled(model.isAsking || model.isStopping)
                        .accessibilityIdentifier("screenshotIncludeDraft")
                    editor("例如：對方在問什麼？", text: $model.question, id: "screenshotQuestion", height: 86)
                } else {
                    Text("本次追問已結束。可重新分享截圖開始討論。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var hasDiscussionModel: Bool {
        #if DEBUG
        ScreenshotOnDeviceModel.isAvailable || (!model.prefersManagedPath && model.hasCloudCredential)
        #else
        ScreenshotOnDeviceModel.isAvailable
        #endif
    }

    @ViewBuilder
    private var questionControls: some View {
        if model.isAsking || isCloudAnswering {
            HStack {
                ProgressView(isCloudAnswering ? "OpenRouter 處理中…" : "正在回答…")
                Spacer()
                Button("停止回答", action: stopQuestion).buttonStyle(.bordered)
            }
        } else if model.isStopping {
            Text("正在停止前一次回答…")
                .font(.footnote).foregroundStyle(.secondary)
        } else {
            if typeSize.isAccessibilitySize {
                VStack(spacing: 8) { questionButtons }
            } else {
                HStack(spacing: 8) { questionButtons }
            }
        }
    }

    private var isCloudAnswering: Bool {
        #if DEBUG
        model.isCloudBusy
        #else
        false
        #endif
    }

    @ViewBuilder
    private var questionButtons: some View {
        if ScreenshotOnDeviceModel.isAvailable {
            Button {
                isEditing = false
                model.ask()
            } label: {
                Text("詢問裝置端 AI").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!model.canAsk)
            .accessibilityIdentifier("screenshotAsk")
        }
        #if DEBUG
        if !model.prefersManagedPath && model.hasCloudCredential {
            Button {
                isEditing = false
                model.prepareCloudQuestion()
            } label: {
                Text("詢問 OpenRouter").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!model.canAsk || model.isCloudBusy)
            .accessibilityIdentifier("screenshotPrepareCloudQuestion")
        }
        #endif
    }

    private func stopQuestion() {
        #if DEBUG
        if model.isCloudBusy {
            model.stopCloudRequest()
            return
        }
        #endif
        model.stopAsking()
    }

    private func editor(_ title: String, text: Binding<String>, id: String, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.medium))
            TextEditor(text: text)
                .font(.body)
                .focused($isEditing)
                .frame(minHeight: height, maxHeight: height)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 7)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                .accessibilityLabel(title)
                .accessibilityIdentifier(id)
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
    }

    private func detail(_ title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(text)
        }
    }
}

#if DEBUG
private struct ScreenshotManagedUsage: View {
    let renewed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var usage: ManagedScreenshotSession.Usage?
    @State private var unlimited = true
    @State private var limit = ""
    @State private var work: Task<Void, Never>?
    @State private var status: String?

    private var validLimit: Int? {
        guard let value = Int(limit), (1...999).contains(value) else { return nil }
        return value
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("本場用量") {
                    if let usage {
                        LabeledContent("已用", value: "\(usage.used) 次")
                            .accessibilityIdentifier("screenshotManagedUsedCount")
                        LabeledContent("目前上限", value: usage.limit.map { "\($0) 次" } ?? "不限")
                        Text("已送往模型的分析與追問都會計入。重新開啟工作階段會保留用量。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if work != nil { ProgressView("正在更新…") }
                    if let status { Text(status).accessibilityIdentifier("screenshotManagedUsageStatus") }
                }
                if usage != nil {
                    Section("使用上限") {
                        Toggle("不限次數", isOn: $unlimited)
                            .accessibilityIdentifier("screenshotManagedUnlimited")
                        if !unlimited {
                            TextField("最多使用次數", text: $limit)
                                .keyboardType(.numberPad)
                                .accessibilityIdentifier("screenshotManagedLimit")
                        }
                        Button("儲存上限") {
                            refresh(change: .limit(unlimited ? nil : validLimit))
                        }
                        .disabled(work != nil || (!unlimited && validLimit == nil))
                        .accessibilityIdentifier("screenshotSaveManagedLimit")
                    }
                }
                Section {
                    if (try? ManagedScreenshotSession.renewalRequest(at: Date())) != nil {
                        Button("重新開啟代管場次", action: renew)
                            .disabled(work != nil)
                            .accessibilityIdentifier("screenshotRenewManagedSession")
                        Text("重新取得最多 15 分鐘的工作階段。場次更新後請再次確認要分析的內容。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button("重新整理用量") { refresh() }
                        .disabled(work != nil)
                }
            }
            .navigationTitle("代管用量")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .disabled(work != nil)
                }
            }
        }
        .interactiveDismissDisabled(work != nil)
        .onAppear { refresh() }
        .onDisappear { work?.cancel() }
    }

    private func refresh(change: ManagedScreenshotSession.UsageChange? = nil) {
        guard work == nil else { return }
        guard let session = ManagedScreenshotSession.provisioned(at: Date()) else {
            usage = nil
            status = "目前沒有有效的代管場次。"
            return
        }
        status = nil
        work = Task {
            defer { work = nil }
            do {
                let result = try await session.usage(change: change) {
                    ManagedScreenshotSession.provisioned(at: Date())?.authorization == session.authorization
                }
                guard !Task.isCancelled else { return }
                usage = result
                unlimited = result.limit == nil
                limit = result.limit.map(String.init) ?? ""
                if change != nil { status = "已儲存上限。" }
            } catch {
                guard !Task.isCancelled else { return }
                status = "無法更新代管用量，請確認場次仍有效後再試。"
            }
        }
    }

    private func renew() {
        guard work == nil else { return }
        status = nil
        work = Task {
            defer { work = nil }
            do {
                try await ManagedScreenshotSession.renew()
                guard !Task.isCancelled else { return }
                renewed()
            } catch {
                guard !Task.isCancelled else { return }
                status = "目前無法重新開啟場次，請稍候再試或取得新的 Demo 授權。"
            }
        }
    }
}

private struct ScreenshotCloudSettings: View {
    @ObservedObject var model: ScreenshotPanelModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusesKey: Bool
    @State private var key = ""
    @State private var workspaceConfirmed = false
    @State private var dedicatedKeyConfirmed = false
    @State private var confirmsRemoval = false

    private var enteredKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section("OpenRouter · Azure") {
                    Text(model.hasCloudCredential ? "已設定截圖助理金鑰" : "尚未設定截圖助理金鑰")
                        .accessibilityIdentifier("screenshotCloudCredentialStatus")
                    Text("每次都會先顯示要分享的文字。你確認後，才會透過 OpenRouter 傳送給 Azure 上的 GPT‑5.4 mini，並使用你的額度。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("截圖助理專用 API 金鑰") {
                    SecureField("輸入 OpenRouter 金鑰", text: $key)
                        .focused($focusesKey)
                        .keyboardType(.asciiCapable)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit { focusesKey = false }
                        .privacySensitive()
                        .accessibilityIdentifier("screenshotCloudAPIKey")
                    Toggle("工作區僅允許 ZDR，且已關閉記錄與資料廣播", isOn: $workspaceConfirmed)
                        .accessibilityIdentifier("screenshotCloudWorkspaceConfirmed")
                    Toggle("專用金鑰已限額，工作區未連接自備 Azure", isOn: $dedicatedKeyConfirmed)
                        .accessibilityIdentifier("screenshotCloudDedicatedKeyConfirmed")
                    Button(model.hasCloudCredential ? "更換金鑰" : "儲存金鑰", action: save)
                        .disabled(!workspaceConfirmed || !dedicatedKeyConfirmed || enteredKey.isEmpty)
                        .accessibilityIdentifier("screenshotCloudSaveKey")
                }
                if model.hasCloudCredential {
                    Section {
                        if confirmsRemoval {
                            Text("移除後，截圖助理需要重新設定才能使用 OpenRouter。")
                                .font(.footnote).foregroundStyle(.secondary)
                            Button(role: .destructive) {
                                if model.removeCloudCredential() { clearForm() }
                            } label: {
                                Text("確認移除金鑰")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityIdentifier("screenshotCloudConfirmRemoveKey")
                            Button("取消") { confirmsRemoval = false }
                        } else {
                            Button(role: .destructive) {
                                confirmsRemoval = true
                            } label: {
                                Text("移除金鑰")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityIdentifier("screenshotCloudRemoveKey")
                        }
                    }
                }
                if let notice = model.notice {
                    Section {
                        Text(notice).accessibilityIdentifier("screenshotCloudSettingsNotice")
                    }
                }
            }
            .navigationTitle("截圖助理的 OpenRouter")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("關閉") { dismiss() }
                        .accessibilityIdentifier("screenshotCloudCloseSettings")
                }
            }
        }
        .onDisappear(perform: clearForm)
    }

    private func save() {
        if model.saveCloudCredential(enteredKey, workspaceConfirmed: workspaceConfirmed, dedicatedKeyConfirmed: dedicatedKeyConfirmed) {
            clearForm()
            dismiss()
        }
    }

    private func clearForm() {
        focusesKey = false
        key = ""
        workspaceConfirmed = false
        dedicatedKeyConfirmed = false
        confirmsRemoval = false
    }
}

private struct ScreenshotCloudReview: View {
    let approval: ScreenshotCloudApproval
    let confirm: (UUID) -> Void
    let cancel: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("模型及費用") {
                    Text("GPT‑5.4 mini")
                    Text("以下文字將透過 OpenRouter 傳送給 Azure。單次費用上限 US$0.006。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("這次分享的對話片段") {
                    Text(verbatim: approval.excerpt)
                        .accessibilityIdentifier("screenshotCloudApprovedExcerpt")
                }
                if let question = approval.question {
                    if !approval.history.isEmpty {
                        Section("這次一併分享的追問紀錄") {
                            ForEach(Array(approval.history.enumerated()), id: \.offset) { _, turn in
                                VStack(alignment: .leading, spacing: 7) {
                                    Text(verbatim: turn.question).font(.subheadline.weight(.semibold))
                                    Text(verbatim: turn.answer)
                                    if let draft = turn.draft { Text(verbatim: draft).foregroundStyle(.secondary) }
                                }
                            }
                        }
                    }
                    Section("這次的問題") {
                        Text(verbatim: question)
                            .accessibilityIdentifier("screenshotCloudApprovedQuestion")
                        if approval.includeDraft {
                            Text("請模型附上回覆草稿").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    Button("確認傳送給 OpenRouter") { confirm(approval.id) }
                        .accessibilityIdentifier("screenshotCloudConfirmRequest")
                }
            }
            .navigationTitle("確認分享文字")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: cancel)
                        .accessibilityIdentifier("screenshotCloudCancelRequest")
                }
            }
        }
    }
}
#endif
