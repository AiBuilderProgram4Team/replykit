import SwiftUI

struct ScreenshotPanel: View {
    @ObservedObject var model: ScreenshotPanelModel
    let copy: (String, Date) -> Bool
    let cancel: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var isEditing: Bool

    var body: some View {
        switch model.phase {
        case .closed:
            Color(uiColor: .systemBackground)
        default:
            VStack(spacing: 0) {
                header
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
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
                if case .ready = model.phase, model.mode == .ask, ScreenshotOnDeviceModel.isAvailable,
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
                Label("僅此裝置", systemImage: "lock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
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
            ProgressView("正在辨識截圖…")
        case .review:
            reviewExcerpt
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
            Text("留下要討論的訊息，刪掉時間、通知或其他無關文字。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            editor("截圖文字", text: $model.excerpt, id: "screenshotExcerpt", height: 148)
            if model.excerpt.utf8.count > ManualSnapshot.maxTextBytes {
                Text("文字太長，請只留下這次要討論的訊息。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button("使用這段對話") {
                isEditing = false
                model.confirm()
            }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!model.canConfirm)
                .accessibilityIdentifier("screenshotConfirm")
        }
    }

    private var assistant: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("已確認的片段").font(.caption).foregroundStyle(.secondary)
                    Text(model.discussion.confirmedText(at: Date()) ?? "")
                        .font(.subheadline)
                        .lineLimit(2)
                        .accessibilityIdentifier("screenshotConfirmedExcerpt")
                }
                Spacer(minLength: 0)
                Button("編輯", action: model.editExcerpt)
                    .frame(minHeight: 44)
                    .accessibilityLabel("編輯截圖文字")
                    .accessibilityIdentifier("screenshotEditExcerpt")
            }
            .padding(12)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))

            if typeSize.isAccessibilitySize {
                VStack(spacing: 6) {
                    modeRow([.reply, .understand])
                    modeRow([.review, .ask])
                }
            } else {
                modeRow(ScreenshotPanelModel.Mode.allCases)
            }

            switch model.mode {
            case .reply: replies
            case .understand: understanding
            case .review: draftReview
            case .ask: questions
            }
        }
    }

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
            sectionTitle("回覆建議")
            ForEach(Array(model.discussion.replies(at: Date()).enumerated()), id: \.element.id) { index, reply in
                VStack(alignment: .leading, spacing: 8) {
                    Text(reply.strategy).font(.caption.weight(.semibold)).foregroundStyle(Color.accentColor)
                    Text(reply.text).font(.body.weight(.medium))
                    Text(reply.tradeoff).font(.footnote).foregroundStyle(.secondary)
                    Button {
                        model.copy(reply, write: copy)
                    } label: {
                        Label("複製並返回", systemImage: "document.on.document")
                            .frame(minHeight: 38)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("複製並返回，\(reply.text)")
                    .accessibilityIdentifier(index == 0 ? "screenshotCopyPrimary" : "screenshotCopyAlternate")
                }
                .padding(13)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
            }
            Text("關閉截圖預覽後，在原聊天室貼上回覆。")
                .font(.footnote).foregroundStyle(.secondary)
        }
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
            if ScreenshotOnDeviceModel.isAvailable {
                Text("由裝置端 AI 回答。").font(.footnote).foregroundStyle(.secondary)
                ForEach(model.discussion.turns) { turn in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: turn.question).font(.subheadline.weight(.semibold))
                        Text(verbatim: turn.response.answer)
                        if let draft = turn.response.replyDraft {
                            detail("可用的回覆草稿", text: draft)
                            Button("複製草稿並返回") { model.copyDraft(for: turn, write: copy) }
                                .buttonStyle(.bordered)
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
            } else {
                Text("這部裝置目前無法使用裝置端 AI。你仍可查看建議、理解對話或檢查草稿。")
                    .accessibilityIdentifier("screenshotAskUnavailable")
            }
        }
    }

    @ViewBuilder
    private var questionControls: some View {
        if model.isAsking {
            HStack {
                ProgressView("正在回答…")
                Spacer()
                Button("停止回答", action: model.stopAsking).buttonStyle(.bordered)
            }
        } else if model.isStopping {
            Text("正在停止前一次回答…")
                .font(.footnote).foregroundStyle(.secondary)
        } else {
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
