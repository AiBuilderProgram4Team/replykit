import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

final class ActionViewController: UIViewController {
    private static let maximumImages = 3

    private enum ImageImportError: Error {
        case tooLarge
    }

    private enum RecognizedContent: Sendable {
        case transcript(ScreenshotTranscript)
        #if DEBUG
        case jpeg(Data, ManagedScreenshotSession.Authorization, count: Int)
        #endif
    }

    private enum ImageBatch: Sendable {
        case text([ScreenshotTranscript.Frame])
        #if DEBUG
        case images(ManagedScreenshotSession.Authorization, [CGImage])
        #endif

        nonisolated func appending(_ url: URL) throws -> Self {
            switch self {
            case .text(let frames):
                let frame = try ActionViewController.recognizedFrame(from: url)
                guard !frame.isEmpty else { throw ContextParserError.recognitionFailed }
                return .text(frames + [frame])
            #if DEBUG
            case .images(let authorization, let images):
                return .images(authorization, images + [try ActionViewController.thumbnail(from: url)])
            #endif
            }
        }

        nonisolated func preview() throws -> RecognizedContent {
            switch self {
            case .text(let frames):
                .transcript(ScreenshotTranscript(frames: frames))
            #if DEBUG
            case .images(let authorization, let images):
                .jpeg(try ActionViewController.managedJPEG(images), authorization, count: images.count)
            #endif
            }
        }
    }

    private enum ImportStep: Sendable {
        case next(ImageBatch)
        case ready(RecognizedContent)
    }

    private let panel = ScreenshotPanelModel()
    private var imageSources: [(provider: NSItemProvider, type: String)] = []
    private var imageLoad: Progress?
    private var completed = false
    #if DEBUG
    private var demoRenewal: Task<Void, Never>?
    #endif

    override func viewDidLoad() {
        super.viewDidLoad()

        let content = ScreenshotPanel(
            model: panel,
            copy: { [weak self] text, expiry in self?.copyAndClose(text, expiresAt: expiry) ?? false },
            cancel: { [weak self] in self?.cancel() },
            reloadAfterRenewal: { [weak self] in self?.reloadAfterRenewal() }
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

    private func reloadAfterRenewal() {
        #if DEBUG
        if panel.restartForManagedSession() { loadImage() }
        #endif
    }

    private func loadImage() {
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
            .flatMap { $0.attachments ?? [] }
        guard (1...Self.maximumImages).contains(providers.count) else {
            panel.showLoadError("請一次分享一至三張聊天截圖。")
            return
        }
        let sources = providers.compactMap { provider -> (NSItemProvider, String)? in
            provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .image) == true })
                .map { (provider, $0) }
        }
        guard sources.count == providers.count else {
            panel.showLoadError("請只選擇聊天截圖，再重新分享。")
            return
        }
        imageSources = sources

        #if DEBUG
        if ManagedScreenshotSession.shouldRenewOnShare(at: Date()) {
            guard demoRenewal == nil else { return }
            demoRenewal = Task { [weak self] in
                try? await ManagedScreenshotSession.renew()
                guard let self, !completed, !Task.isCancelled else { return }
                demoRenewal = nil
                loadImportedImages()
            }
            return
        }
        #endif
        loadImportedImages()
    }

    private func loadImportedImages() {
        guard !imageSources.isEmpty else { return }
        #if DEBUG
        if let authorization = panel.managedReviewAuthorization, authorization.inputScope == .confirmedImage {
            loadImage(at: 0, into: .images(authorization, []))
            return
        }
        #endif
        loadImage(at: 0, into: .text([]))
    }

    private func loadImage(at index: Int, into batch: ImageBatch) {
        let source = imageSources[index]
        let last = index == imageSources.count - 1
        imageLoad = source.provider.loadFileRepresentation(forTypeIdentifier: source.type) { [weak self] url, _ in
            let result = Result<ImportStep, Error> {
                guard let url else { throw ContextParserError.invalidFrame }
                let accumulated = try batch.appending(url)
                return last ? .ready(try accumulated.preview()) : .next(accumulated)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, !completed else { return }
                imageLoad = nil
                switch result {
                case let .success(.next(accumulated)):
                    loadImage(at: index + 1, into: accumulated)
                case let .success(.ready(.transcript(transcript))):
                    imageSources = []
                    panel.showTranscript(transcript)
                #if DEBUG
                case let .success(.ready(.jpeg(data, authorization, count))):
                    imageSources = []
                    panel.showManagedImage(data, authorization: authorization, imageCount: count)
                #endif
                case .failure(ImageImportError.tooLarge):
                    imageSources = []
                    panel.showLoadError("截圖超過大小限制。請減少張數或裁切對話區後再分享。")
                case .failure:
                    imageSources = []
                    panel.showLoadError("有截圖無法辨識。請重選較清楚的 PNG、JPEG 或 HEIC 截圖。")
                }
            }
        }
    }

    private nonisolated static func readImage(from url: URL) throws -> Data {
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
        return data
    }

    private nonisolated static func recognizedFrame(from url: URL) throws -> ScreenshotTranscript.Frame {
        try ContextParser.scanImportedImage(readImage(from: url), frameID: UUID()).screenshotFrame
    }

    #if DEBUG
    private nonisolated static let managedImageEdge = 1_500

    private nonisolated static func thumbnail(from url: URL) throws -> CGImage {
        let input = try readImage(from: url)
        guard let source = CGImageSourceCreateWithData(input as CFData, nil), CGImageSourceGetCount(source) == 1,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: managedImageEdge
              ] as CFDictionary) else { throw ContextParserError.invalidFrame }
        return image
    }

    private nonisolated static func managedJPEG(_ images: [CGImage]) throws -> Data {
        guard let first = images.first else { throw ContextParserError.invalidFrame }
        let image = images.count == 1 ? first : try contactSheet(images)
        for quality in [0.82, 0.65, 0.48, 0.3] {
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw ContextParserError.invalidFrame }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            if CGImageDestinationFinalize(destination), output.length <= ManagedScreenshotSession.maxJPEGBytes {
                return output as Data
            }
        }
        throw ImageImportError.tooLarge
    }

    private nonisolated static func contactSheet(_ images: [CGImage]) throws -> CGImage {
        let gap = 8
        let gutters = gap * (images.count - 1)
        let horizontalScale = min(1, Double(managedImageEdge - gutters) / Double(images.map(\.width).reduce(0, +)))
        let verticalScale = min(1, Double(managedImageEdge - gutters) / Double(images.map(\.height).reduce(0, +)))
        let horizontal = horizontalScale >= verticalScale
        let scale = horizontal ? horizontalScale : verticalScale
        let sizes = images.map { image in
            (width: max(1, Int(Double(image.width) * scale)), height: max(1, Int(Double(image.height) * scale)))
        }
        let widths = sizes.map(\.width)
        let heights = sizes.map(\.height)
        let width = horizontal ? widths.reduce(0, +) + gutters : (widths.max() ?? 0)
        let height = horizontal ? (heights.max() ?? 0) : heights.reduce(0, +) + gutters
        guard width <= managedImageEdge, height <= managedImageEdge,
              let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw ImageImportError.tooLarge
        }
        canvas.setFillColor(red: 0.16, green: 0.17, blue: 0.19, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        canvas.interpolationQuality = .high
        var position = 0
        for (image, size) in zip(images, sizes) {
            let x = horizontal ? position : 0
            let y = height - size.height - (horizontal ? 0 : position)
            canvas.draw(image, in: CGRect(x: x, y: y, width: size.width, height: size.height))
            position += (horizontal ? size.width : size.height) + gap
        }
        guard let image = canvas.makeImage() else { throw ContextParserError.invalidFrame }
        return image
    }
    #endif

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
        #if DEBUG
        demoRenewal?.cancel()
        demoRenewal = nil
        #endif
        imageLoad?.cancel()
        imageLoad = nil
        imageSources = []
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
    @Published private(set) var transcript: ScreenshotTranscript?
    @Published private(set) var transcriptSection: Int?
    @Published private var mappedTranscriptSections: Set<Int> = []
    private var transcriptEdits: [Int: String] = [:]
    @Published var draft = "" {
        didSet { tone = nil }
    }
    @Published var question = ""
    @Published var includeDraft = false
    #if DEBUG
    @Published private(set) var hasCloudCredential = false
    @Published private(set) var cloudApproval: ScreenshotCloudApproval?
    @Published private(set) var cloudReplies: [ScreenshotCloudReply] = []
    @Published private(set) var activeManagedMode: ManagedScreenshotSession.Mode?
    @Published private(set) var managedConversation: ManagedScreenshotConversation?
    @Published private(set) var managedImage: Data?
    @Published private(set) var managedImageCount = 0
    @Published private(set) var isManagedImageResult = false
    @Published private var cloudTask: Task<Void, Never>?
    private var cloudTimeout: Task<Void, Never>?
    private var runningCloudApproval: ScreenshotCloudApproval?
    private var runningImageRequest: UUID?
    private var imageReviewAuthorization: ManagedScreenshotSession.Authorization?
    private var cloudTurnCredentials: [UUID: UUID] = [:]
    private let cloudCredentials = ScreenshotCloudCredentialStore()
    var isCloudBusy: Bool { cloudTask != nil }
    var managedReviewAuthorization: ManagedScreenshotSession.Authorization? {
        ManagedScreenshotSession.provisioned(at: Date())?.authorization
    }
    var prefersManagedPath: Bool { ManagedScreenshotSession.remembersManagedPath() }

    var canAskManagedFollowUp: Bool {
        guard canStartModel, let conversation = managedConversation, conversation.supportsFollowUp else { return false }
        return ManagedScreenshotSession.acceptsFollowUp(excerpt: conversation.excerpt, question: question)
    }
    #endif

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
        canStartModel && !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && question.utf8.count <= ScreenshotDiscussion.maxQuestionBytes
    }

    var isStopping: Bool { !isAsking && questionTask != nil }

    private var canStartModel: Bool {
        #if DEBUG
        guard cloudTask == nil, cloudApproval == nil else { return false }
        #endif
        return questionTask == nil
    }

    func beginExpiryTimer() {
        #if DEBUG
        hasCloudCredential = (try? cloudCredentials.read()) != nil
        #endif
        expiryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(ManualSnapshot.lifetime))
            guard !Task.isCancelled else { return }
            self?.expire()
        }
    }

    func showTranscript(_ recognized: ScreenshotTranscript) {
        guard case .loading = phase, activeTime() != nil else { return }
        transcript = recognized
        phase = .review
        if recognized.sections.count == 1 { selectTranscriptSection(0) }
    }

    func selectTranscriptSection(_ index: Int) {
        guard case .review = phase, activeTime() != nil, transcriptSection != index,
              let text = transcript?.text(for: index, rightIsMe: mappedTranscriptSections.contains(index)) else { return }
        if let transcriptSection { transcriptEdits[transcriptSection] = excerpt }
        transcriptSection = index
        excerpt = transcriptEdits[index] ?? text
        notice = nil
    }

    var rightSideIsMe: Bool {
        transcriptSection.map(mappedTranscriptSections.contains) ?? false
    }

    var transcriptSource: ScreenshotTranscript.Source? {
        guard let transcriptSection else { return nil }
        return transcript?.section(at: transcriptSection)?.source
    }

    var hasTranscriptEdits: Bool {
        guard let transcriptSection,
              let recognized = transcript?.text(for: transcriptSection, rightIsMe: rightSideIsMe) else { return false }
        return excerpt != recognized
    }

    var canMapCurrentTranscript: Bool {
        guard let transcriptSection else { return false }
        return transcript?.hasTwoSides(for: transcriptSection) == true && !hasTranscriptEdits
    }

    func setRightSideIsMe(_ value: Bool) {
        guard case .review = phase, activeTime() != nil, canMapCurrentTranscript,
              let transcriptSection, let text = transcript?.text(for: transcriptSection, rightIsMe: value) else { return }
        if value { mappedTranscriptSections.insert(transcriptSection) }
        else { mappedTranscriptSections.remove(transcriptSection) }
        excerpt = text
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
        #if DEBUG
        guard !isManagedImageResult, managedImage == nil else { return }
        #endif
        clearDiscussion()
        phase = .review
    }

    func reviewDraft() {
        guard case .ready = phase, let now = activeTime() else { return }
        tone = discussion.review(draft, at: now)
        notice = tone == nil ? "請輸入一小段想檢查的草稿。" : nil
    }

    func ask() {
        guard case .ready = phase, let now = activeTime(), canStartModel,
              ScreenshotOnDeviceModel.isAvailable else {
            return
        }
        #if DEBUG
        discardCloudIfKeyChanged()
        #endif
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
        #if DEBUG
        discardCloudIfKeyChanged()
        #endif
        guard case .ready = phase, let now = activeTime(),
              let result = discussion.copyDraft(for: turn, at: now) else { return }
        if !write(result.text, result.expiresAt) { notice = "未能複製，請再試一次。" }
    }

    func close() {
        expiryTask?.cancel()
        expiryTask = nil
        clearDiscussion()
        clearTranscript()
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
        clearTranscript()
        phase = .expired
    }

    private func clearTranscript() {
        excerpt = ""
        transcript = nil
        transcriptSection = nil
        mappedTranscriptSections.removeAll()
        transcriptEdits.removeAll()
        #if DEBUG
        managedImage = nil
        managedImageCount = 0
        isManagedImageResult = false
        imageReviewAuthorization = nil
        #endif
    }

    private func clearDiscussion() {
        #if DEBUG
        clearCloudState()
        #endif
        stopAsking()
        discussion.clear()
        draft = ""
        question = ""
        includeDraft = false
        notice = nil
    }

    #if DEBUG
    func restartForManagedSession() -> Bool {
        guard activeTime() != nil else { return false }
        clearDiscussion()
        clearTranscript()
        phase = .loading
        return true
    }

    func showManagedImage(_ image: Data, authorization: ManagedScreenshotSession.Authorization?, imageCount: Int = 1) {
        guard case .loading = phase, activeTime() != nil, let authorization, managedReviewAuthorization == authorization,
              (1...3).contains(imageCount)
        else {
            showLoadError("代管工作階段已變更，請重新分享截圖。")
            return
        }
        managedImage = image
        managedImageCount = imageCount
        imageReviewAuthorization = authorization
        phase = .review
    }

    func analyzeManagedImage(replyLanguage: ManagedScreenshotSession.ReplyLanguage, sameConversationConfirmed: Bool) {
        guard case .review = phase, let image = managedImage, let now = activeTime(), canStartModel,
              managedImageCount == 1 || sameConversationConfirmed,
              let session = ManagedScreenshotSession.provisioned(at: now),
              session.authorization == imageReviewAuthorization else {
            notice = "代管工作階段已變更，請重新分享截圖。"
            return
        }
        let id = UUID()
        runningImageRequest = id
        activeManagedMode = session.mode
        mode = .reply
        phase = .ready
        notice = nil
        cloudTask = Task { [weak self] in
            defer { self?.finishImageRequest(id) }
            do {
                let (workspace, replies) = try await session.imageWorkspace(id: id, jpeg: image, replyLanguage: replyLanguage) { [weak self] in
                    await self?.maySendImage(id: id, authorization: session.authorization) == true
                }
                guard let self, !Task.isCancelled, maySendImage(id: id, authorization: session.authorization) else { return }
                guard let excerpt = workspace.imageExcerpt, let now = activeTime(),
                      discussion.confirm(excerpt, capturedAt: capturedAt, at: now),
                      let revision = discussion.confirmedRevision(at: now) else { throw ManagedScreenshotSession.Failure.invalidResult }
                managedConversation = .init(id: id, excerpt: excerpt, workspace: workspace, supportsFollowUp: true)
                cloudReplies = replies.enumerated().map { index, reply in
                    .init(reply: reply, excerptRevision: revision, credentialRevision: session.revision,
                          managedMode: session.mode, possibleReaction: workspace.candidates[index].possibleReaction)
                }
                managedImage = nil
                imageReviewAuthorization = nil
                isManagedImageResult = true
            } catch {
                guard let self, !Task.isCancelled, maySendImage(id: id, authorization: session.authorization) else { return }
                phase = .review
                activeManagedMode = nil
                if case .httpStatus(429)? = error as? ManagedScreenshotSession.Failure {
                    notice = "代管 AI 目前無法接收更多請求。請查看「代管用量」或稍候再試。"
                } else if case let .httpStatus(status)? = error as? ManagedScreenshotSession.Failure {
                    notice = "AI 沒有完成這次圖片分析（HTTP \(status)）。"
                } else {
                    notice = "AI 沒有完成這次圖片分析。"
                }
            }
        }
        cloudTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(38))
            guard !Task.isCancelled, let self, runningImageRequest == id else { return }
            stopCloudRequest()
            notice = "圖片分析逾時，請再試一次。"
        }
    }

    private func maySendImage(id: UUID, authorization: ManagedScreenshotSession.Authorization) -> Bool {
        guard case .ready = phase, runningImageRequest == id, managedImage != nil, activeTime() != nil else { return false }
        return managedReviewAuthorization == authorization
    }

    private func finishImageRequest(_ id: UUID) {
        if runningImageRequest == id {
            runningImageRequest = nil
            cloudTimeout?.cancel()
            cloudTimeout = nil
            if managedImage != nil, managedReviewAuthorization != imageReviewAuthorization {
                managedImage = nil
                imageReviewAuthorization = nil
                activeManagedMode = nil
                phase = .unavailable("這次圖片分析的工作階段已結束。請重新分享截圖。")
            }
        }
        cloudTask = nil
    }

    func saveCloudCredential(_ key: String, workspaceConfirmed: Bool, dedicatedKeyConfirmed: Bool) -> Bool {
        guard case .ready = phase, activeTime() != nil else {
            notice = "這次截圖已失效，請重新分享。"
            return false
        }
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard OpenRouterReplyClient.validateKey(key) else {
            notice = "金鑰格式不正確，請檢查 OpenRouter 專用金鑰。"
            return false
        }
        clearCloudState()
        stopAsking()
        discussion.resetQuestions()
        do {
            try cloudCredentials.save(
                key,
                workspaceConfirmed: workspaceConfirmed, dedicatedKeyConfirmed: dedicatedKeyConfirmed
            )
            hasCloudCredential = true
            notice = nil
            return true
        } catch {
            notice = "無法儲存金鑰，請解鎖 iPhone 後重試。"
            return false
        }
    }

    func removeCloudCredential() -> Bool {
        clearCloudState()
        stopAsking()
        discussion.resetQuestions()
        do {
            try cloudCredentials.remove()
            hasCloudCredential = false
            notice = nil
            return true
        } catch {
            notice = "無法移除金鑰，請解鎖 iPhone 後重試。"
            return false
        }
    }

    func prepareCloudReply() {
        guard let scope = cloudScope(), let excerpt = discussion.confirmedText(at: scope.now) else { return }
        guard excerpt.utf8.count <= OpenRouterReplyClient.maxContextBytes else {
            notice = "請編輯片段，只留下要交給模型的文字。"
            return
        }
        cloudApproval = .init(
            excerptRevision: scope.excerpt, credentialRevision: scope.credential, operation: .reply(excerpt)
        )
    }

    func confirmManagedWorkspace(authorized original: ManagedScreenshotSession.Authorization,
                                 replyLanguage: ManagedScreenshotSession.ReplyLanguage) {
        let approvedText = excerpt
        guard case .review = phase, let now = activeTime(), canStartModel,
              let session = ManagedScreenshotSession.provisioned(at: now), session.authorization == original else {
            notice = "代管 AI 的工作階段已變更，請重新核對文字。"
            return
        }
        guard original.inputScope.accepts(approvedText) else {
            notice = "這段文字超出代管 AI 工作階段的允許範圍。"
            return
        }
        confirm()
        guard case .ready = phase,
              let revision = discussion.confirmedRevision(at: now) else { return }
        activeManagedMode = original.mode
        startCloudRequest(.init(excerptRevision: revision, credentialRevision: session.revision,
                                operation: .managedWorkspace(approvedText, original.mode, replyLanguage)))
    }

    func prepareCloudQuestion() {
        guard let scope = cloudScope(),
              let request = discussion.beginQuestion(question, includeDraft: includeDraft, at: scope.now) else { return }
        do {
            let payload = try ScreenshotOnDeviceModel.prompt(for: request, maxBytes: OpenRouterReplyClient.maxDiscussionPayloadBytes)
            let preview = try JSONDecoder().decode(ScreenshotOnDeviceModel.Prompt.self, from: Data(payload.utf8))
            cloudApproval = .init(
                excerptRevision: scope.excerpt, credentialRevision: scope.credential,
                operation: .discussion(request, payload, preview)
            )
        } catch {
            discussion.cancelQuestion(request)
            notice = "請縮短已確認的片段或問題，再準備雲端追問。"
        }
    }

    func sendManagedFollowUp() {
        guard let conversation = managedConversation, let reply = cloudReplies.first,
              canAskManagedFollowUp, reply.managedMode == .live else { return }
        startCloudRequest(.init(excerptRevision: reply.excerptRevision, credentialRevision: reply.credentialRevision,
                                operation: .managedFollowUp(conversation.id, conversation.excerpt, question,
                                                            conversation.turns.last)))
    }

    func cancelCloudApproval() {
        if case let .discussion(question, _, _)? = cloudApproval?.operation {
            discussion.cancelQuestion(question)
        }
        cloudApproval = nil
    }

    func approveCloudRequest(id: UUID) {
        guard let approval = cloudApproval, approval.id == id else { return }
        startCloudRequest(approval)
    }

    private func startCloudRequest(_ approval: ScreenshotCloudApproval) {
        guard case .ready = phase, let now = activeTime(),
              discussion.confirmedRevision(at: now) == approval.excerptRevision,
              currentCredentialRevision(managedMode: approval.managedMode, at: now) == approval.credentialRevision else {
            cancelCloudApproval()
            notice = "片段或金鑰已變更，請重新確認。"
            return
        }
        cloudApproval = nil
        runningCloudApproval = approval
        notice = nil
        cloudTask = Task { [weak self] in
            defer { self?.finishCloudTask(approval) }
            let client = OpenRouterReplyClient()
            let allowed: @Sendable () async -> Bool = { [weak self] in
                await self?.maySendCloud(approval) == true
            }
            do {
                switch approval.operation {
                case let .reply(excerpt):
                    guard let self, let credential = try cloudCredentials.read(),
                          credential.revision == approval.credentialRevision else { return }
                    let replies = try await client.reply(to: excerpt, key: credential.key, allowDispatch: allowed)
                    publishCloudReplies(replies, for: approval)
                case let .managedWorkspace(excerpt, mode, replyLanguage):
                    guard let self, let now = activeTime(), let session = ManagedScreenshotSession.provisioned(at: now),
                          session.revision == approval.credentialRevision, session.mode == mode else { return }
                    let (workspace, replies) = try await session.workspace(id: approval.id, excerpt: excerpt,
                                                                           replyLanguage: replyLanguage,
                                                                           allowDispatch: allowed)
                    guard maySendCloud(approval), !Task.isCancelled else { return }
                    managedConversation = ManagedScreenshotConversation(
                        id: approval.id, excerpt: excerpt, workspace: workspace,
                        supportsFollowUp: session.authorization.inputScope == .confirmedExcerpt
                    )
                    publishCloudReplies(replies, reactions: workspace.candidates.map(\.possibleReaction), for: approval)
                case let .managedFollowUp(workspaceID, excerpt, query, previous):
                    guard let self, let now = activeTime(), let session = ManagedScreenshotSession.provisioned(at: now),
                          session.revision == approval.credentialRevision, managedConversation?.id == workspaceID else { return }
                    let answer = try await session.followUp(id: approval.id, workspaceID: workspaceID, excerpt: excerpt,
                                                           question: query, previous: previous, allowDispatch: allowed)
                    guard maySendCloud(approval), !Task.isCancelled, managedConversation?.id == workspaceID else { return }
                    managedConversation?.turns.append(.init(question: query, answer: answer))
                    if question == query { question = "" }
                case let .discussion(request, payload, _):
                    guard let self, let credential = try cloudCredentials.read(),
                          credential.revision == approval.credentialRevision else { return }
                    let response = try await client.discuss(approvedPayload: payload, key: credential.key, allowDispatch: allowed)
                    guard maySendCloud(approval), !Task.isCancelled, let now = activeTime() else { return }
                    if discussion.accept(.init(answer: response.answer, replyDraft: response.replyDraft), for: request, at: now) {
                        if let turn = discussion.turns.last {
                            cloudTurnCredentials[turn.id] = approval.credentialRevision
                        }
                        question = ""
                        includeDraft = false
                    } else {
                        notice = "OpenRouter 的回答無法使用。你可以改用本機工具。"
                    }
                }
            } catch {
                guard let self, !Task.isCancelled, maySendCloud(approval) else { return }
                if approval.managedMode != nil {
                    if let urlError = error as? URLError {
                        notice = "ReplyKit 代管連線失敗（\(urlError.errorCode)）。"
                    } else if case .followUpUnanswered? = error as? ManagedScreenshotSession.Failure {
                        notice = "代管 AI 這次沒有提供可用回答，請改寫問題後再試。"
                    } else if case let .httpStatus(status)? = error as? ManagedScreenshotSession.Failure {
                        notice = status == 429 ? "代管 AI 的使用額度已達上限。" : "ReplyKit 代管服務無法回覆（HTTP \(status)）。"
                    } else {
                        notice = "ReplyKit 代管服務目前無法回覆，請稍後再試。"
                    }
                    return
                }
                switch error as? OpenRouterReplyClient.Failure {
                case .ineligibleKey:
                    notice = "OpenRouter 金鑰或帳戶額度不符。請檢查專用金鑰與限額。"
                case .ineligibleRoute:
                    notice = "目前找不到符合設定的 OpenRouter 模型路徑。"
                case .invalidContext:
                    notice = "要分享的文字太長，請縮短後重新確認。"
                default:
                    notice = "OpenRouter 目前無法完成這次請求。你仍可使用本機工具。"
                }
            }
        }
        cloudTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(24))
            guard !Task.isCancelled, let self, runningCloudApproval?.id == approval.id else { return }
            stopCloudRequest()
            notice = approval.managedMode == nil ? "OpenRouter 請求逾時。" : "ReplyKit 代管服務回覆逾時。"
        }
    }

    func stopCloudRequest() {
        cloudTask?.cancel()
        cloudTimeout?.cancel()
        cloudTimeout = nil
        if case let .discussion(question, _, _)? = runningCloudApproval?.operation {
            discussion.cancelQuestion(question)
        }
        runningCloudApproval = nil
        if runningImageRequest != nil {
            runningImageRequest = nil
            activeManagedMode = nil
            if managedImage != nil { phase = .review }
        }
    }

    func copyCloudReply(_ reply: ScreenshotCloudReply, write: (String, Date) -> Bool) {
        copyCloudText(reply.text, scopedTo: reply, write: write)
    }

    func copyManagedDraft(write: (String, Date) -> Bool) {
        guard let conversation = managedConversation, let reply = cloudReplies.first, reply.managedMode != nil else { return }
        copyCloudText(conversation.workspace.draft.text, scopedTo: reply, write: write)
    }

    private func copyCloudText(_ text: String, scopedTo reply: ScreenshotCloudReply, write: (String, Date) -> Bool) {
        guard case .ready = phase, let now = activeTime(),
              cloudReplies.contains(where: { $0.id == reply.id }),
              discussion.confirmedRevision(at: now) == reply.excerptRevision,
              let expiry = discussion.confirmedExpiry(at: now) else { return }
        guard currentCredentialRevision(managedMode: reply.managedMode, at: now) == reply.credentialRevision else {
            cloudReplies = []
            managedConversation = nil
            notice = "這次回覆已失效，請重新生成。"
            return
        }
        if !write(text, min(expiry, now.addingTimeInterval(120))) {
            notice = "未能複製，請再試一次。"
        }
    }

    private func cloudScope() -> (now: Date, excerpt: UUID, credential: UUID)? {
        guard case .ready = phase, let now = activeTime(), canStartModel,
              !prefersManagedPath, let excerpt = discussion.confirmedRevision(at: now) else { return nil }
        discardCloudIfKeyChanged()
        guard let credential = try? cloudCredentials.read() else {
            hasCloudCredential = false
            notice = "請先設定截圖助理的 OpenRouter 金鑰。"
            return nil
        }
        return (now, excerpt, credential.revision)
    }

    private func maySendCloud(_ approval: ScreenshotCloudApproval) -> Bool {
        guard case .ready = phase, runningCloudApproval?.id == approval.id, let now = activeTime(),
              discussion.confirmedRevision(at: now) == approval.excerptRevision else { return false }
        return currentCredentialRevision(managedMode: approval.managedMode, at: now) == approval.credentialRevision
    }

    private func currentCredentialRevision(managedMode: ManagedScreenshotSession.Mode?, at now: Date) -> UUID? {
        if let managedMode {
            guard let session = ManagedScreenshotSession.provisioned(at: now), session.mode == managedMode else { return nil }
            return session.revision
        }
        return (try? cloudCredentials.read())?.revision
    }

    private func publishCloudReplies(_ replies: [OfflineReply], reactions: [String?] = [],
                                     for approval: ScreenshotCloudApproval) {
        guard maySendCloud(approval), !Task.isCancelled else { return }
        cloudReplies = replies.enumerated().map { index, reply in
            ScreenshotCloudReply(reply: reply, excerptRevision: approval.excerptRevision,
                                 credentialRevision: approval.credentialRevision, managedMode: approval.managedMode,
                                 possibleReaction: reactions.indices.contains(index) ? reactions[index] : nil)
        }
    }

    private func clearCloudState() {
        cancelCloudApproval()
        stopCloudRequest()
        cloudReplies = []
        managedConversation = nil
        activeManagedMode = nil
        cloudTurnCredentials.removeAll()
    }

    private func discardCloudIfKeyChanged() {
        guard !cloudTurnCredentials.isEmpty || !cloudReplies.isEmpty else { return }
        let current = (try? cloudCredentials.read())?.revision
        if cloudTurnCredentials.values.contains(where: { $0 != current }) {
            cloudTurnCredentials.removeAll()
            discussion.resetQuestions()
        }
        if cloudReplies.contains(where: { currentCredentialRevision(managedMode: $0.managedMode, at: Date()) != $0.credentialRevision }) {
            cloudReplies = []
            managedConversation = nil
        }
    }

    private func finishCloudTask(_ approval: ScreenshotCloudApproval) {
        if runningCloudApproval?.id == approval.id { stopCloudRequest() }
        cloudTask = nil
    }
    #endif
}
