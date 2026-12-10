import UIKit
import UniformTypeIdentifiers

final class KeyboardViewController: UIInputViewController {
    private enum Panel: Equatable {
        case typing
        case suggestion(OfflineSuggestion.Answer)
        case agent(available: Bool, review: OfflineToneReview?)
        case modelReplies([OfflineReply]?)
    }

    private enum ToolPanel { case assistance, agent, modelReplies }

    private enum ReplySource { case offline, model }

    private enum CopyState { case ready, copied, unavailable }

    private enum ReplyChoice: Int {
        case primary = 1
        case alternate

        var suffix: String { self == .primary ? "Primary" : "Alternate" }

        func selectionIdentifier(for source: ReplySource) -> String {
            (source == .model ? "keyboardModelSelect" : "keyboardSelect") + suffix
        }
    }

    private let keys = UIStackView()
    private let status = UILabel()
    private let contextExcerpt = UILabel()
    private let statusIcon = UIImageView()
    private let details = UIStackView()
    private let detailScroll = UIScrollView()
    private let footer = UIStackView()
    private let footerHint = UILabel()
    private lazy var handoffSteps = label("", style: .caption1, color: .secondaryLabel)
    private let store = SnapshotStore.appGroupStore()
    private var actionButtons: [UIButton] = []
    private var refreshTask: Task<Void, Never>?
    private var assistance = OfflineAssistance()
    private var toneReview: OfflineToneReview?
    private var selectedReply: ReplyChoice? {
        didSet { copyState = .ready }
    }
    private var copyState = CopyState.ready
    private var replyButtons: [ReplyChoice: UIButton] = [:]
    private var usesNumbers = false
    private var toolPanel = ToolPanel.assistance
    private var renderedPanel: Panel?

    private static let background = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0.09, alpha: 1)
            : UIColor(white: 0.95, alpha: 1)
    }
    private static let surface = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0.18, alpha: 1)
            : UIColor(white: 1, alpha: 1)
    }
    private static let accent = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.52, green: 0.74, blue: 0.64, alpha: 1)
            : UIColor(red: 0.09, green: 0.38, blue: 0.30, alpha: 1)
    }

    private lazy var closePanel = button(
        "返回鍵盤", identifier: "Cancel", symbol: "keyboard", showsTitle: false
    ) { [weak self] in
        guard let self else { return }
        toolPanel = .assistance
        assistance.cancel()
        toneReview = nil
        selectedReply = nil
        refreshStatus()
    }
    private lazy var agent = button("Agent", identifier: "Agent") { [weak self] in
        guard let self else { return }
        assistance.cancel()
        selectedReply = nil
        toolPanel = .agent
        refreshStatus()
    }
    private lazy var modelRepliesButton = button(
        "AI 回覆", identifier: "keyboardModelReplies", symbol: "sparkles", showsTitle: false
    ) { [weak self] in
        guard let self else { return }
        toolPanel = .modelReplies
        selectedReply = nil
        refreshStatus()
    }
    private lazy var copyReplyButton = button("複製回覆", identifier: "keyboardCopySelectedReply") { [weak self] in
        self?.copySelectedReply()
    }
    private lazy var footerGlobe = globeButton()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Self.background
        actionButtons = [
            actionButton("回覆", for: .reply),
            actionButton("解析", for: .understand),
            actionButton("評估", for: .review),
        ]

        status.font = .preferredFont(forTextStyle: .caption1)
        status.adjustsFontForContentSizeCategory = true
        status.numberOfLines = 1
        status.textColor = .secondaryLabel
        status.accessibilityIdentifier = "keyboardContextStatus"
        status.setContentHuggingPriority(.required, for: .vertical)
        statusIcon.contentMode = .scaleAspectFit
        statusIcon.isAccessibilityElement = false
        statusIcon.translatesAutoresizingMaskIntoConstraints = false
        contextExcerpt.font = .preferredFont(forTextStyle: .caption2)
        contextExcerpt.adjustsFontForContentSizeCategory = true
        contextExcerpt.textColor = .label
        contextExcerpt.lineBreakMode = .byTruncatingTail
        contextExcerpt.accessibilityIdentifier = "keyboardContextExcerpt"
        let contextLabels = UIStackView(arrangedSubviews: [status, contextExcerpt])
        contextLabels.axis = .vertical
        let header = UIStackView(arrangedSubviews: [statusIcon, contextLabels])
        header.alignment = .center
        header.spacing = 6
        let tabStrip = keyRow(actionButtons + [agent])
        tabStrip.spacing = 2
        let tabs = UIView()
        tabs.addSubview(tabStrip)
        tabStrip.translatesAutoresizingMaskIntoConstraints = false
        let tabHeight = tabs.heightAnchor.constraint(equalToConstant: 44)
        tabHeight.priority = .defaultHigh
        for button in tabStrip.arrangedSubviews {
            button.setContentCompressionResistancePriority(.required, for: .vertical)
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        }
        let content = UIView()
        content.addSubview(keys)
        content.addSubview(detailScroll)
        keys.axis = .vertical
        keys.spacing = 4
        keys.distribution = .fillEqually
        details.axis = .vertical
        details.spacing = 0
        detailScroll.addSubview(details)
        for child in [keys, detailScroll, details] {
            child.translatesAutoresizingMaskIntoConstraints = false
        }
        detailScroll.alwaysBounceVertical = false

        footerHint.font = .preferredFont(forTextStyle: .caption2)
        footerHint.adjustsFontForContentSizeCategory = true
        footerHint.textColor = .secondaryLabel
        footerHint.numberOfLines = 2
        footerHint.textAlignment = .center
        footerHint.accessibilityIdentifier = "keyboardHandoffHint"
        footer.alignment = .center
        footer.spacing = 6
        footer.setContentHuggingPriority(.required, for: .vertical)
        for child in [footerGlobe, footerHint, copyReplyButton, modelRepliesButton, closePanel] {
            footer.addArrangedSubview(child)
        }
        copyReplyButton.setContentHuggingPriority(.required, for: .horizontal)
        copyReplyButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        let copyHeight = copyReplyButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        copyHeight.priority = .defaultHigh
        copyHeight.isActive = true
        closePanel.setContentHuggingPriority(.required, for: .horizontal)
        footerGlobe.setContentHuggingPriority(.required, for: .horizontal)
        let globeWidth = footerGlobe.widthAnchor.constraint(greaterThanOrEqualToConstant: 44)
        globeWidth.priority = .defaultHigh
        let modelRepliesWidth = modelRepliesButton.widthAnchor.constraint(equalToConstant: 44)
        modelRepliesWidth.priority = .defaultHigh

        let layout = UIStackView(arrangedSubviews: [header, tabs, content, footer])
        layout.axis = .vertical
        layout.spacing = 3
        layout.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(layout)
        NSLayoutConstraint.activate([
            layout.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            layout.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            layout.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            layout.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -2),
            view.heightAnchor.constraint(greaterThanOrEqualToConstant: 270),
            contextLabels.topAnchor.constraint(equalTo: header.topAnchor),
            contextLabels.bottomAnchor.constraint(equalTo: header.bottomAnchor),
            statusIcon.widthAnchor.constraint(equalToConstant: 15),
            statusIcon.heightAnchor.constraint(equalTo: statusIcon.widthAnchor),
            tabHeight,
            tabs.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            tabStrip.topAnchor.constraint(equalTo: tabs.topAnchor),
            tabStrip.bottomAnchor.constraint(equalTo: tabs.bottomAnchor),
            tabStrip.leadingAnchor.constraint(equalTo: tabs.leadingAnchor),
            tabStrip.trailingAnchor.constraint(lessThanOrEqualTo: tabs.trailingAnchor),
            modelRepliesWidth,
            closePanel.widthAnchor.constraint(equalToConstant: 44),
            globeWidth,
            keys.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            keys.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            keys.topAnchor.constraint(equalTo: content.topAnchor),
            keys.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            detailScroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            detailScroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            detailScroll.topAnchor.constraint(equalTo: content.topAnchor),
            detailScroll.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            details.leadingAnchor.constraint(equalTo: detailScroll.contentLayoutGuide.leadingAnchor),
            details.trailingAnchor.constraint(equalTo: detailScroll.contentLayoutGuide.trailingAnchor),
            details.topAnchor.constraint(equalTo: detailScroll.contentLayoutGuide.topAnchor),
            details.bottomAnchor.constraint(equalTo: detailScroll.contentLayoutGuide.bottomAnchor),
            details.widthAnchor.constraint(equalTo: detailScroll.frameLayoutGuide.widthAnchor),
        ])
        refreshStatus()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        makeKeys()
        refreshStatus()
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
                guard let self else { return }
                refreshStatus()
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        refreshTask?.cancel()
        refreshTask = nil
        toolPanel = .assistance
        assistance = OfflineAssistance()
        toneReview = nil
        selectedReply = nil
        refreshStatus()
        super.viewWillDisappear(animated)
    }

    override func textDidChange(_ textInput: (any UITextInput)?) {
        super.textDidChange(textInput)
        inputChanged()
    }

    override func selectionDidChange(_ textInput: (any UITextInput)?) {
        super.selectionDidChange(textInput)
        inputChanged()
    }

    private func makeKeys() {
        keys.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let rows = usesNumbers ? ["1234567890", "-/:;()$&@", ".,?!'"] : ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
        for row in rows {
            keys.addArrangedSubview(keyRow(row.map { character in
                button(String(character), key: true) { [weak self] in
                    self?.textDocumentProxy.insertText(String(character))
                    self?.inputChanged()
                }
            }))
        }

        let mode = button(usesNumbers ? "ABC" : "123", key: true) { [weak self] in
            self?.usesNumbers.toggle()
            self?.makeKeys()
        }
        let space = button("空格", identifier: "Space", key: true) { [weak self] in
            self?.textDocumentProxy.insertText(" ")
            self?.inputChanged()
        }
        let delete = button("刪除", identifier: "Delete", symbol: "delete.left", showsTitle: false, key: true) { [weak self] in
            self?.textDocumentProxy.deleteBackward()
            self?.inputChanged()
        }
        var controls = [mode, space, delete]
        if needsInputModeSwitchKey { controls.insert(globeButton(), at: 0) }
        let controlRow = keyRow(controls)
        controlRow.distribution = .fill
        space.setContentHuggingPriority(.defaultLow - 1, for: .horizontal)
        for control in controls where control !== space {
            control.widthAnchor.constraint(equalToConstant: 54).isActive = true
        }
        keys.addArrangedSubview(controlRow)
    }

    private func actionButton(_ title: String, for action: AssistanceAction) -> UIButton {
        button(title, identifier: action.rawValue) { [weak self] in self?.request(action) }
    }

    private func request(_ action: AssistanceAction) {
        let now = Date()
        let snapshot = try? store?.read(at: now)
        toolPanel = .assistance
        toneReview = nil
        selectedReply = nil
        assistance.request(
            action, snapshot: snapshot, at: now, language: .traditionalChinese,
            replyLanguage: OfflineResponseLanguage.forReply(to: snapshot?.text ?? "")
        )
        refreshStatus()
    }

    private func inputChanged() {
        if case .result = assistance.state { assistance.cancel() }
        if toolPanel == .modelReplies { toolPanel = .assistance }
        toneReview = nil
        selectedReply = nil
        refreshStatus()
    }

    private func reviewTone() {
        let now = Date()
        toneReview = OfflineToneReview(snapshot: try? store?.read(at: now), at: now)
        refreshStatus()
    }

    private func selectReply(_ choice: ReplyChoice) {
        if validatedReplies(at: Date()) != nil {
            selectedReply = choice
        }
        refreshStatus()
    }

    private func copySelectedReply() {
        guard let selectedReply, let replies = validatedReplies(at: Date()) else {
            refreshStatus()
            return
        }

        let reply = selectedReply == .primary ? replies.primary : replies.alternate
        let pasteboard = UIPasteboard.general
        let changeCount = pasteboard.changeCount
        pasteboard.setItems(
            [[UTType.plainText.identifier: reply.text]],
            options: [.localOnly: true, .expirationDate: replies.expiresAt]
        )
        copyState = pasteboard.changeCount != changeCount ? .copied : .unavailable
        refreshStatus()
    }

    private func validatedReplies(at now: Date) -> (primary: OfflineReply, alternate: OfflineReply, expiresAt: Date)? {
        guard let snapshot = try? store?.read(at: now),
              let suggestion = assistance.copy(snapshot: snapshot, at: now), suggestion.action == .reply else {
            return nil
        }

        if toolPanel == .modelReplies {
            guard case let .modelReplies(shown?) = renderedPanel, shown.count == 2,
                  let current = try? store?.modelReplies(for: snapshot, at: now), shown == current else {
                return nil
            }
            return (current[0], current[1], snapshot.expiresAt)
        }

        guard toolPanel == .assistance, renderedPanel == .suggestion(suggestion.answer),
              case let .reply(primary, alternate) = suggestion.answer else {
            return nil
        }
        return (primary, alternate, suggestion.expiresAt)
    }

    private func refreshStatus() {
        let now = Date()
        let snapshot = try? store?.read(at: now)
        assistance.recheck(snapshot: snapshot, at: now)
        if toneReview?.matches(snapshot: snapshot, at: now) == false {
            toneReview = nil
        }
        let available = OfflineAssistance.canRequest(snapshot: snapshot, at: now)
        actionButtons.forEach { $0.isEnabled = available }

        var selectedAction: AssistanceAction?
        let panel: Panel
        if toolPanel == .agent {
            panel = .agent(available: available, review: toneReview)
        } else if case let .result(suggestion) = assistance.state {
            selectedAction = suggestion.action
            if toolPanel == .modelReplies, let snapshot {
                panel = .modelReplies(try? store?.modelReplies(for: snapshot, at: now))
            } else {
                panel = .suggestion(suggestion.answer)
            }
        } else {
            toolPanel = .assistance
            panel = .typing
            selectedReply = nil
        }

        if let snapshot, available {
            let expiry = snapshot.expiresAt.formatted(date: .omitted, time: .standard)
            status.text = assistance.state == .contextChanged
                ? "脈絡已更新，有效至 \(expiry)"
                : "對話脈絡有效至 \(expiry)"
            contextExcerpt.text = "已確認片段：\(snapshot.previewText)"
            contextExcerpt.isHidden = false
        } else {
            status.text = "先在 ReplyKit 加入對話脈絡"
            contextExcerpt.text = nil
            contextExcerpt.isHidden = true
        }
        statusIcon.image = UIImage(systemName: available ? "checkmark.circle" : "circle.dashed")
        statusIcon.tintColor = available ? Self.accent : .secondaryLabel
        footerGlobe.isHidden = !needsInputModeSwitchKey
        if renderedPanel != panel {
            if case .modelReplies = panel { selectedReply = nil }
            render(panel)
            for (action, button) in zip(AssistanceAction.allCases, actionButtons) {
                setSelected(action == selectedAction, on: button)
            }
            setSelected(toolPanel == .agent, on: agent)
        }
        if case let .suggestion(.reply(primary, alternate)) = panel {
            updateHandoff(primary: primary, alternate: alternate, source: .offline)
        } else if case let .modelReplies(replies?) = panel, replies.count == 2 {
            updateHandoff(primary: replies[0], alternate: replies[1], source: .model)
        }
    }

    private func render(_ panel: Panel) {
        renderedPanel = panel
        keys.isHidden = panel != .typing
        detailScroll.isHidden = panel == .typing
        footer.isHidden = panel == .typing
        footerHint.accessibilityLabel = nil
        footerHint.accessibilityIdentifier = "keyboardHandoffHint"
        modelRepliesButton.isHidden = true
        copyReplyButton.isHidden = true
        details.arrangedSubviews.forEach { $0.removeFromSuperview() }
        replyButtons.removeAll()
        detailScroll.setContentOffset(.zero, animated: false)

        switch panel {
        case .typing:
            break
        case let .modelReplies(replies):
            footerHint.accessibilityIdentifier = "keyboardModelHandoffHint"
            footerHint.text = "OpenRouter"
            if let replies, replies.count == 2 {
                for (reply, choice) in zip(replies, [ReplyChoice.primary, .alternate]) {
                    addPreviewRow(
                        title: reply.strategy, text: reply.text, identifier: "keyboardModelReply" + choice.suffix,
                        tradeoff: reply.tradeoff, replyChoice: choice, source: .model
                    )
                }
                details.addArrangedSubview(handoffSteps)
            } else {
                addPreviewRow(
                    title: "到 ReplyKit 生成 AI 回覆",
                    text: "在 ReplyKit 的「助理」確認同一段對話，開啟「AI 回覆」後再回到聊天鍵盤。",
                    identifier: "keyboardModelReplyGuide"
                )
            }
        case let .agent(available, review):
            footerHint.text = "本機語氣檢查"
            let check = button("這句會不會太直接？", identifier: "keyboardAgentTone", symbol: "bubble.left") {
                [weak self] in self?.reviewTone()
            }
            check.contentHorizontalAlignment = .leading
            check.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            check.isEnabled = available
            details.addArrangedSubview(check)
            if let review {
                addPreviewRow(title: "建議", text: review.advice, identifier: "keyboardAgentAdvice")
                addPreviewRow(title: "理由", text: review.reason, identifier: "keyboardAgentReason")
                addPreviewRow(title: "取捨", text: review.tradeoff, identifier: "keyboardAgentTradeoff")
            } else {
                addPreviewRow(
                    title: "檢查已確認的片段",
                    text: "要檢查其他句子，請在 ReplyKit 貼入並確認原句。",
                    identifier: "keyboardAgentGuide"
                )
            }
        case let .suggestion(answer):
            footerHint.text = "本機範例"
            switch answer {
            case let .reply(primary, alternate):
                modelRepliesButton.isHidden = false
                addPreviewRow(
                    title: primary.strategy, text: primary.text, identifier: "keyboardReplyPrimary",
                    tradeoff: primary.tradeoff, replyChoice: .primary
                )
                addPreviewRow(
                    title: alternate.strategy, text: alternate.text, identifier: "keyboardReplyAlternate",
                    tradeoff: alternate.tradeoff, replyChoice: .alternate
                )
                details.addArrangedSubview(handoffSteps)
            case let .understand(fact, unknown):
                addPreviewRow(title: "觀察", text: fact, identifier: "keyboardAnalysisFact")
                addPreviewRow(title: "仍不確定", text: unknown, identifier: "keyboardAnalysisUnknown")
            case let .review(guidance):
                addPreviewRow(title: "草稿自我檢查", text: guidance, identifier: "keyboardReviewGuide")
            }
        }
    }

    private func updateHandoff(primary: OfflineReply, alternate: OfflineReply, source: ReplySource) {
        copyReplyButton.isHidden = selectedReply == nil
        let sourceName = source == .model ? "AI 回覆" : "本機回覆"
        if let selectedReply {
            let strategy = selectedReply == .primary ? primary.strategy : alternate.strategy
            let selection = "第 \(selectedReply.rawValue) 則「\(strategy)」"
            let destination = source == .model ? "「助理」的「AI 回覆」" : "「助理」"
            let instructions: String
            switch copyState {
            case .ready:
                footerHint.text = "\(sourceName) · 已選 \(selectedReply.rawValue)"
                instructions = "\(sourceName) \(selection)。點「複製回覆」後，在聊天輸入欄核對對象再貼上。"
            case .copied:
                footerHint.text = "已複製，請核對對象再貼上。"
                instructions = "\(sourceName) \(selection)已複製，請在聊天輸入欄核對對象再貼上。"
            case .unavailable:
                footerHint.text = "請到 ReplyKit 複製"
                instructions = "無法確認複製。請到 ReplyKit 的\(destination)選 \(selection)複製，再核對對象並貼上。"
            }
            footerHint.accessibilityLabel = instructions
            handoffSteps.text = instructions
            handoffSteps.isHidden = false
        } else {
            footerHint.text = "\(sourceName) · 選一則回覆"
            footerHint.accessibilityLabel = nil
            handoffSteps.isHidden = true
        }
        for (choice, button) in replyButtons {
            let selected = selectedReply == choice
            guard button.isSelected != selected else { continue }
            button.isSelected = selected
            button.configuration?.image = UIImage(systemName: selected ? "checkmark.circle.fill" : "circle")
            button.configuration?.baseForegroundColor = selected ? Self.accent : .secondaryLabel
            if selected {
                button.accessibilityTraits.insert(.selected)
            } else {
                button.accessibilityTraits.remove(.selected)
            }
        }
    }

    private func addPreviewRow(
        title: String, text: String, identifier: String, tradeoff: String? = nil,
        replyChoice: ReplyChoice? = nil, source: ReplySource = .offline
    ) {
        if !details.arrangedSubviews.isEmpty {
            let divider = UIView()
            divider.backgroundColor = .separator
            divider.heightAnchor.constraint(equalToConstant: 1 / max(traitCollection.displayScale, 1)).isActive = true
            details.addArrangedSubview(divider)
        }
        let displayTitle = replyChoice.map { "\($0.rawValue) · \(title)" } ?? title
        let heading = label(displayTitle, style: .footnote, color: .label)
        let body = label(text, style: .footnote, color: .secondaryLabel)
        body.accessibilityIdentifier = identifier
        let copy = UIStackView(arrangedSubviews: [heading, body])
        copy.axis = .vertical
        copy.spacing = 3
        let line = UIStackView(arrangedSubviews: [copy])
        line.alignment = .center
        line.spacing = 6
        let row = UIStackView(arrangedSubviews: [line])
        row.axis = .vertical
        row.spacing = 3
        row.layoutMargins = UIEdgeInsets(top: 8, left: 2, bottom: 8, right: 2)
        row.isLayoutMarginsRelativeArrangement = true
        if let tradeoff {
            let explanation = label(tradeoff, style: .caption1, color: .secondaryLabel)
            explanation.accessibilityIdentifier = identifier + "Tradeoff"
            explanation.isHidden = true
            let info = button(
                "策略詳情，\(title)", identifier: identifier + "Details", symbol: "info.circle", showsTitle: false
            )
            info.widthAnchor.constraint(equalToConstant: 44).isActive = true
            info.accessibilityValue = "已收合"
            info.addAction(UIAction { [weak explanation, weak info] _ in
                guard let explanation else { return }
                explanation.isHidden.toggle()
                info?.accessibilityValue = explanation.isHidden ? "已收合" : "已展開"
                info?.configuration?.image = UIImage(systemName: explanation.isHidden ? "info.circle" : "info.circle.fill")
            }, for: .touchUpInside)
            line.addArrangedSubview(info)
            row.addArrangedSubview(explanation)
        }
        if let replyChoice {
            let select = button(
                "選擇\(displayTitle)", identifier: replyChoice.selectionIdentifier(for: source),
                symbol: "circle", showsTitle: false
            ) {
                [weak self] in self?.selectReply(replyChoice)
            }
            select.widthAnchor.constraint(equalToConstant: 44).isActive = true
            line.addArrangedSubview(select)
            replyButtons[replyChoice] = select
        }
        details.addArrangedSubview(row)
    }

    private func label(_ title: String, style: UIFont.TextStyle, color: UIColor) -> UILabel {
        let label = UILabel()
        label.text = title
        label.font = .preferredFont(forTextStyle: style)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = color
        label.numberOfLines = 0
        return label
    }

    private func button(
        _ title: String, identifier: String? = nil, symbol: String? = nil, showsTitle: Bool = true,
        key: Bool = false, action: (() -> Void)? = nil
    ) -> UIButton {
        let button = UIButton(type: .system)
        var configuration = key ? UIButton.Configuration.filled() : UIButton.Configuration.plain()
        configuration.title = showsTitle ? title : nil
        configuration.image = symbol.flatMap { UIImage(systemName: $0) }
        configuration.baseForegroundColor = key ? .label : .secondaryLabel
        if key { configuration.baseBackgroundColor = Self.surface }
        configuration.cornerStyle = .fixed
        configuration.background.cornerRadius = key ? 6 : 9
        configuration.contentInsets = key ? .zero : NSDirectionalEdgeInsets(
            top: 0, leading: showsTitle ? 9 : 0, bottom: 0, trailing: showsTitle ? 9 : 0
        )
        if !showsTitle {
            let touchHeight = button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
            touchHeight.priority = .defaultHigh
            touchHeight.isActive = true
        }
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = .preferredFont(forTextStyle: key ? .body : .footnote)
            return attributes
        }
        button.configuration = configuration
        button.accessibilityIdentifier = identifier ?? title
        button.accessibilityLabel = title
        if let action { button.addAction(UIAction { _ in action() }, for: .touchUpInside) }
        return button
    }

    private func globeButton() -> UIButton {
        let button = button("切換鍵盤", identifier: "Switch keyboard", symbol: "globe", showsTitle: false)
        button.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        return button
    }

    private func setSelected(_ selected: Bool, on button: UIButton) {
        button.configuration?.background.backgroundInsets = NSDirectionalEdgeInsets(
            top: 8, leading: 0, bottom: 8, trailing: 0
        )
        button.configuration?.background.strokeWidth = selected ? 1 : 0
        button.configuration?.background.strokeColor = .secondaryLabel.withAlphaComponent(0.45)
        button.configuration?.baseForegroundColor = selected ? .label : .secondaryLabel
        if selected {
            button.accessibilityTraits.insert(.selected)
        } else {
            button.accessibilityTraits.remove(.selected)
        }
    }

    private func keyRow(_ buttons: [UIButton]) -> UIStackView {
        let row = UIStackView(arrangedSubviews: buttons)
        row.spacing = 4
        row.distribution = .fillEqually
        return row
    }
}
