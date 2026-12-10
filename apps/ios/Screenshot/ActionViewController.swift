import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

final class ActionViewController: UIViewController {
    private enum ImageImportError: Error {
        case tooLarge
    }

    private let panel = ScreenshotPanelModel()
    private var imageLoad: Progress?
    private var completed = false

    override func viewDidLoad() {
        super.viewDidLoad()

        let content = ScreenshotPanel(
            model: panel,
            copy: { [weak self] text, expiry in self?.copyAndClose(text, expiresAt: expiry) ?? false },
            cancel: { [weak self] in self?.cancel() }
        )
        let hosting = UIHostingController(rootView: content)
        addChild(hosting)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        hosting.didMove(toParent: self)
        panel.beginExpiryTimer()
        loadImage()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        releaseSession()
    }

    private func loadImage() {
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
            .flatMap { $0.attachments ?? [] }
        guard providers.count == 1, let provider = providers.first,
              let type = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .image) == true })
        else {
            panel.showLoadError("請一次分享一張聊天截圖。")
            return
        }

        imageLoad = provider.loadFileRepresentation(forTypeIdentifier: type) { [weak self] url, _ in
            let result = Result {
                guard let url else { throw ContextParserError.invalidFrame }
                return try Self.recognizedText(from: url)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                imageLoad = nil
                switch result {
                case let .success(recognized) where !recognized.isEmpty:
                    panel.showExcerpt(recognized)
                case .failure(ImageImportError.tooLarge):
                    panel.showLoadError("這張圖片太大。請先裁切對話區，再分享給 ReplyKit。")
                default:
                    panel.showLoadError("這張圖未能辨識出對話。請分享較清楚的 PNG、JPEG 或 HEIC 截圖。")
                }
            }
        }
    }

    private nonisolated static func recognizedText(from url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let limit = ContextParser.maximumImportBytes
        guard let data = try file.read(upToCount: limit + 1), !data.isEmpty else {
            throw ContextParserError.invalidFrame
        }
        guard data.count <= limit else { throw ImageImportError.tooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { throw ContextParserError.invalidFrame }
        guard (1...4096).contains(width), (1...4096).contains(height),
              width * height <= 5_000_000 else { throw ImageImportError.tooLarge }
        let draft = try ContextParser.scanImportedImage(data, frameID: UUID())
        return draft.messages.map(\.text).joined(separator: "\n")
    }

    private func copyAndClose(_ text: String, expiresAt: Date) -> Bool {
        guard !completed, let extensionContext, Date() < expiresAt else { return false }
        let clipboard = UIPasteboard.general
        let priorCount = clipboard.changeCount
        clipboard.setItems(
            [[UTType.utf8PlainText.identifier: text]],
            options: [.localOnly: true, .expirationDate: expiresAt]
        )
        guard clipboard.changeCount != priorCount else { return false }
        releaseSession()
        extensionContext.completeRequest(returningItems: nil)
        return true
    }

    private func cancel() {
        guard !completed else { return }
        releaseSession()
        extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
    }

    private func releaseSession() {
        completed = true
        imageLoad?.cancel()
        imageLoad = nil
        panel.close()
    }
}

@MainActor
final class ScreenshotPanelModel: ObservableObject {
    enum Phase {
        case loading
        case review
        case ready
        case unavailable(String)
        case expired
        case closed
    }

    enum Mode: String, CaseIterable {
        case reply = "回覆"
        case understand = "理解"
        case review = "草稿"
        case ask = "追問"

        var accessibilityID: String {
            switch self {
            case .reply: "screenshotModeReply"
            case .understand: "screenshotModeUnderstand"
            case .review: "screenshotModeReview"
            case .ask: "screenshotModeAsk"
            }
        }
    }

    @Published private(set) var phase = Phase.loading
    @Published private(set) var discussion = ScreenshotDiscussion()
    @Published private(set) var tone: OfflineToneReview?
    @Published private(set) var isAsking = false
    @Published private(set) var notice: String?
    @Published private var questionTask: Task<Void, Never>?
    @Published var mode = Mode.reply {
        didSet { notice = nil }
    }
    @Published var excerpt = ""
    @Published var draft = "" {
        didSet { tone = nil }
    }
    @Published var question = ""
    @Published var includeDraft = false

    private let capturedAt = Date()
    private var expiryTask: Task<Void, Never>?
    private var questionTimeout: Task<Void, Never>?
    private var pendingQuestion: ScreenshotDiscussion.Question?

    var canConfirm: Bool {
        !excerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && excerpt.utf8.count <= ManualSnapshot.maxTextBytes
    }

    var canReview: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && draft.utf8.count <= ScreenshotDiscussion.maxDraftBytes
    }

    var canAsk: Bool {
        questionTask == nil && !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && question.utf8.count <= ScreenshotDiscussion.maxQuestionBytes
    }

    var isStopping: Bool { !isAsking && questionTask != nil }

    func beginExpiryTimer() {
        expiryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(ManualSnapshot.lifetime))
            guard !Task.isCancelled else { return }
            self?.expire()
        }
    }

    func showExcerpt(_ text: String) {
        guard case .loading = phase, activeTime() != nil else { return }
        excerpt = text
        phase = .review
    }

    func showLoadError(_ message: String) {
        guard case .loading = phase, activeTime() != nil else { return }
        phase = .unavailable(message)
    }

    func confirm() {
        guard case .review = phase, let now = activeTime() else { return }
        guard discussion.confirm(excerpt, capturedAt: capturedAt, at: now) else {
            notice = "請保留可辨識的對話文字，再試一次。"
            return
        }
        notice = nil
        mode = .reply
        phase = .ready
    }

    func editExcerpt() {
        guard case .ready = phase, activeTime() != nil else { return }
        clearDiscussion()
        phase = .review
    }

    func reviewDraft() {
        guard case .ready = phase, let now = activeTime() else { return }
        tone = discussion.review(draft, at: now)
        notice = tone == nil ? "請輸入一小段想檢查的草稿。" : nil
    }

    func ask() {
        guard case .ready = phase, let now = activeTime(), questionTask == nil,
              ScreenshotOnDeviceModel.isAvailable else {
            return
        }
        guard let request = discussion.beginQuestion(question, includeDraft: includeDraft, at: now) else {
            notice = "請縮短問題，或重新分享截圖開始新的討論。"
            return
        }
        pendingQuestion = request
        isAsking = true
        notice = nil
        questionTask = Task { [weak self] in
            defer { self?.questionTask = nil }
            do {
                let response = try await ScreenshotOnDeviceModel.answer(request)
                guard !Task.isCancelled, let self, let now = activeTime() else { return }
                if discussion.accept(response, for: request, at: now) {
                    question = ""
                    includeDraft = false
                } else {
                    notice = "這次沒有收到可用的回覆，可以再試一次。"
                }
                finishQuestion(request)
            } catch is CancellationError {
                guard !Task.isCancelled, let self else { return }
                finishQuestion(request)
            } catch {
                guard !Task.isCancelled, let self, activeTime() != nil else { return }
                notice = (error as? ScreenshotOnDeviceModel.Failure)?.localizedDescription
                    ?? "裝置端 AI 目前無法回答這個問題。"
                finishQuestion(request)
            }
        }
        questionTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled, let self, pendingQuestion == request else { return }
            stopAsking()
            notice = "裝置端 AI 回答逾時。請縮短問題，稍後再試。"
        }
    }

    func stopAsking() {
        questionTask?.cancel()
        if let request = pendingQuestion { finishQuestion(request) }
    }

    func copy(_ reply: ScreenshotDiscussion.ReplyCandidate, write: (String, Date) -> Bool) {
        guard case .ready = phase, let now = activeTime(),
              let result = discussion.copyReply(reply, at: now) else { return }
        if !write(result.text, result.expiresAt) { notice = "未能複製，請再試一次。" }
    }

    func copyDraft(for turn: ScreenshotDiscussion.Turn, write: (String, Date) -> Bool) {
        guard case .ready = phase, let now = activeTime(),
              let result = discussion.copyDraft(for: turn, at: now) else { return }
        if !write(result.text, result.expiresAt) { notice = "未能複製，請再試一次。" }
    }

    func close() {
        expiryTask?.cancel()
        expiryTask = nil
        clearDiscussion()
        excerpt = ""
        phase = .closed
    }

    private func finishQuestion(_ request: ScreenshotDiscussion.Question) {
        discussion.cancelQuestion(request)
        pendingQuestion = nil
        questionTimeout?.cancel()
        questionTimeout = nil
        isAsking = false
    }

    private func activeTime() -> Date? {
        let now = Date()
        guard capturedAt <= now, now.timeIntervalSince(capturedAt) < ManualSnapshot.lifetime else {
            expire()
            return nil
        }
        return now
    }

    private func expire() {
        if case .closed = phase { return }
        clearDiscussion()
        excerpt = ""
        phase = .expired
    }

    private func clearDiscussion() {
        stopAsking()
        discussion.clear()
        draft = ""
        question = ""
        includeDraft = false
        notice = nil
    }
}
