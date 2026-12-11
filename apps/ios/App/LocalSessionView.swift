import SwiftUI
import UniformTypeIdentifiers

struct LocalSessionView: View {
    private enum Overlap: String, CaseIterable, Identifiable {
        case separate = "另存一段"
        case newer = "接在後面"
        case older = "接在前面"

        var id: Self { self }

        var direction: CaptureSession.ConfirmedOverlap.Direction? {
            switch self {
            case .separate: nil
            case .newer: .newer
            case .older: .older
            }
        }
    }

    private struct Correction: Identifiable {
        enum Author: Hashable {
            case direct(ContextSpeaker)
            case groupMember

            var speaker: ContextSpeaker {
                if case let .direct(speaker) = self { return speaker }
                return .unknown
            }
        }

        let id: UUID
        let sessionID: UUID
        let version: Int
        let earlierLines: [CaptureSession.Line]
        var text: String
        var author: Author
        var groupSender: String

        var groupLabel: String { groupSender.trimmingCharacters(in: .whitespacesAndNewlines) }
        var quotedLineID: UUID?

        init(line: CaptureSession.Line, earlierLines: [CaptureSession.Line], sessionID: UUID, version: Int) {
            id = line.id
            self.sessionID = sessionID
            self.version = version
            self.earlierLines = earlierLines
            text = line.text
            author = line.attribution.groupSender == nil ? .direct(line.speaker) : .groupMember
            groupSender = line.attribution.groupSender ?? ""
            quotedLineID = line.attribution.quotedLineID
        }
    }

    private enum ImageRegionChoice: String, CaseIterable {
        case wholeImage = "整張"
        case topHalf = "上半部"
        case bottomHalf = "下半部"
        case rectangle = "自訂矩形"
    }

    private struct ImageTicket {
        let id = UUID()
        let sessionID: UUID
        let version: Int
        let region: ContextParser.ImportRegion
    }

    private struct ImageRead: Identifiable {
        let ticket: ImageTicket
        let url: URL

        var id: UUID { ticket.id }
    }

    private struct ImagePreview: Identifiable {
        let ticket: ImageTicket
        let selection: ContextSelection
        let recognizedSession: CaptureSession
        let previousSegment: CaptureSession.Segment?

        var id: UUID { ticket.id }
    }

    private struct ReplySelection {
        let segmentID: UUID
        let sessionID: UUID
        let version: Int
    }

    @AppStorage("localMemoryOwner") private var ownerID = ""
    @AppStorage("localMemoryConversation") private var conversationID = ""
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isEnteringSegment: Bool
    let replacesDraft: Bool
    let useForReply: (String) -> Bool
    @State private var session: CaptureSession?
    @State private var input = ""
    @State private var overlap: Overlap = .separate
    @State private var overlapCount = 1
    @State private var correction: Correction?
    @State private var status = ""
    @State private var current: CaptureSession.View?
    @State private var sessionScope: PreferenceScope?
    @State private var pendingReplySelection: ReplySelection?
    @State private var outcomeReview: OutcomeReviewSource?
    @State private var imageRegionChoice = ImageRegionChoice.wholeImage
    @State private var cropLeft = 0
    @State private var cropTop = 0
    @State private var cropRight = 100
    @State private var cropBottom = 100
    @State private var imageTicket: ImageTicket?
    @State private var imageRead: ImageRead?
    @State private var imagePreview: ImagePreview?

    private var selectedScope: PreferenceScope? {
        guard let owner = UUID(uuidString: ownerID), let conversation = UUID(uuidString: conversationID) else { return nil }
        return PreferenceScope(ownerID: owner, conversationID: conversation)
    }

    private var imageRegion: ContextParser.ImportRegion? {
        switch imageRegionChoice {
        case .wholeImage: .wholeImage
        case .topHalf: .topHalf
        case .bottomHalf: .bottomHalf
        case .rectangle:
            ContextParser.ImportRectangle(left: cropLeft, top: cropTop, right: cropRight, bottom: cropBottom)
                .map(ContextParser.ImportRegion.rectangle)
        }
    }

    var body: some View {
        Form {
            if let current, let session {
                Section {
                    LabeledContent("到期時間", value: session.expiresAt.formatted(date: .omitted, time: .standard))
                    if let sessionScope {
                        LabeledContent("對話代碼", value: sessionScope.conversationID.uuidString)
                    }
                    TextField("貼上對話，每行一則訊息", text: $input, axis: .vertical)
                        .focused($isEnteringSegment)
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
                    Picker("截圖辨識範圍", selection: $imageRegionChoice) {
                        ForEach(ImageRegionChoice.allCases, id: \.self) { choice in
                            Text(choice.rawValue).tag(choice)
                        }
                    }
                    .accessibilityIdentifier("sessionImageRegion")
                    .accessibilityValue(imageRegionChoice.rawValue)
                    .disabled(imageRead != nil)
                    if imageRegionChoice == .rectangle {
                        importRectangleControls
                            .disabled(imageRead != nil)
                    }
                    Button("選擇對話截圖", action: chooseImage)
                        .accessibilityIdentifier("chooseSessionImage")
                        .disabled(imageRead != nil || imageRegion == nil)
                    if imageRead != nil { ProgressView("正在這部裝置辨識文字") }
                    Button("結束並清除對話內容", role: .destructive, action: stop)
                        .accessibilityIdentifier("stopLocalSession")
                } header: {
                    Text("整理對話")
                } footer: {
                    Text("只會使用你加入的片段，前後對話可能有缺漏。")
                        .accessibilityIdentifier("sessionCoverageNotice")
                }

                ForEach(Array(current.segments.enumerated()), id: \.element.id) { index, segment in
                    Section {
                        Self.continuityNotice(for: segment.gaps, identifier: "sessionSegmentContinuity")
                        ForEach(Array(segment.lines.enumerated()), id: \.element.id) { position, line in
                            lineRow(line, earlierLines: segment.lines.prefix(position), sessionID: session.id,
                                    version: current.version)
                        }
                        Button("用這段對話回覆") {
                            let selection = ReplySelection(segmentID: segment.id, sessionID: session.id, version: current.version)
                            if replacesDraft {
                                pendingReplySelection = selection
                            } else {
                                handOff(selection)
                            }
                        }
                        .accessibilityIdentifier("useSessionSegmentForReply")
                        if let sessionScope {
                            Button("回顧溝通結果") {
                                guard refresh(at: Date()), self.current?.version == current.version else { return }
                                outcomeReview = OutcomeReviewSource(scope: sessionScope, sessionID: session.id, version: current.version,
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
                    Text("你可以貼上訊息或選擇截圖。內容最多在這部裝置保留五分鐘。")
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
            else {
                outcomeReview = nil
                if scenePhase == .background {
                    correction = nil
                    clearImageImport()
                }
            }
        }
        .onChange(of: selectedScope) {
            if let sessionScope, sessionScope != selectedScope { stop() }
        }
        .alert("取代目前草稿？", isPresented: Binding(
            get: { pendingReplySelection != nil },
            set: { if !$0 { pendingReplySelection = nil } }
        ), presenting: pendingReplySelection) { selection in
            Button("取代草稿") { handOff(selection) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("這段對話會取代助理裡尚未確認的內容。")
        }
        .sheet(item: $correction) { current in
            CorrectionForm(correction: current, save: applyCorrection)
        }
        .sheet(item: $outcomeReview) { source in
            OutcomeReviewView(source: source) { now in
                session?.id == source.sessionID && refresh(at: now) && selectedScope == source.scope
                    && current?.version == source.version
            }
        }
        .background {
            if let ticket = imageTicket {
                ImagePicker(ticket: ticket, receive: receiveImage)
                    .id(ticket.id)
            }
        }
        .task(id: imageRead?.id) {
            if let imageRead { await recognizeImage(imageRead) }
        }
        .sheet(item: $imagePreview) { preview in
            ImageReview(preview: preview) { roomConfirmed, overlap in
                appendImage(preview, roomConfirmed: roomConfirmed, confirming: overlap)
            }
            .id(preview.id)
        }
    }

    private func lineRow(
        _ line: CaptureSession.Line, earlierLines: ArraySlice<CaptureSession.Line>, sessionID: UUID, version: Int
    ) -> some View {
        Button {
            guard refresh(at: Date()), session?.id == sessionID, current?.version == version else { return }
            correction = Correction(line: line, earlierLines: Array(earlierLines), sessionID: sessionID, version: version)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                let name = line.attribution.groupSender == nil ? Self.speakerLabel(line.speaker) : "群組成員"
                Text("\(name) · \(Self.certaintyLabel(line.certainty))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if let groupSender = line.attribution.groupSender {
                    Text(verbatim: groupSender).font(.caption)
                }
                if let quote = line.attribution.quotedLineID,
                   let position = earlierLines.firstIndex(where: { $0.id == quote }) {
                    Text("引用第 \(position + 1) 則").font(.caption)
                }
                Text(line.text).foregroundStyle(.primary)
            }
        }
        .privacySensitive()
    }

    private static func speakerLabel(_ speaker: ContextSpeaker) -> String {
        switch speaker {
        case .unknown: "未指定說話者"
        case .me: "我"
        case .other: "對方"
        }
    }

    private static func certaintyLabel(_ certainty: ContextCoverage.Certainty) -> String {
        switch certainty {
        case .confirmed: "已確認文字"
        case .unconfirmed: "文字未確認"
        case .ocrUncertain: "辨識可能有誤"
        }
    }

    @ViewBuilder
    private static func continuityNotice(for gaps: [ContextCoverage.Gap], identifier: String) -> some View {
        let internalCount = Set(gaps.compactMap { gap -> UUID? in
            guard case let .between(after, _, _) = gap else { return nil }
            return after
        }).count
        let unknownRange = gaps.contains { $0.location == .unknown }
        if internalCount > 0 || unknownRange {
            let internalNotice = internalCount > 0 ? "有 \(internalCount) 處訊息可能不連續。" : ""
            let unknownNotice = unknownRange ? "部分訊息的涵蓋範圍無法確定。" : ""
            Text(internalNotice + unknownNotice)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier(identifier)
        }
    }

    private var importRectangleControls: some View {
        Group {
            Text("從左上角計算百分比，辨識只會使用選定範圍內的像素。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Stepper("左界 \(cropLeft)%", value: $cropLeft, in: 0...(cropRight - 1))
                .accessibilityIdentifier("sessionImageCropLeft")
            Stepper("上界 \(cropTop)%", value: $cropTop, in: 0...(cropBottom - 1))
                .accessibilityIdentifier("sessionImageCropTop")
            Stepper("右界 \(cropRight)%", value: $cropRight, in: (cropLeft + 1)...100)
                .accessibilityIdentifier("sessionImageCropRight")
            Stepper("下界 \(cropBottom)%", value: $cropBottom, in: (cropTop + 1)...100)
                .accessibilityIdentifier("sessionImageCropBottom")
        }
    }

    private func chooseImage() {
        guard imageTicket == nil, sessionScope == nil || sessionScope == selectedScope,
              refresh(at: Date()), let session, let imageRegion
        else { return }
        imageTicket = ImageTicket(sessionID: session.id, version: session.version, region: imageRegion)
        status = ""
    }

    private func receiveImage(_ ticket: ImageTicket, result: Result<URL, Error>) {
        guard imageTicket?.id == ticket.id else { return }
        imageTicket = nil
        guard matchingSession(ticket, at: Date()) != nil else { return }
        switch result {
        case let .success(url):
            imageRead = ImageRead(ticket: ticket, url: url)
        case let .failure(error):
            if (error as? CocoaError)?.code != .userCancelled {
                status = "無法開啟所選的截圖。"
            }
        }
    }

    private func matchingSession(_ ticket: ImageTicket, at now: Date) -> CaptureSession? {
        guard sessionScope == nil || sessionScope == selectedScope,
              refresh(at: now), let session,
              session.id == ticket.sessionID, session.version == ticket.version
        else { return nil }
        return session
    }

    private func recognizeImage(_ read: ImageRead) async {
        defer { if imageRead?.id == read.id { imageRead = nil } }
        guard !Task.isCancelled, let active = matchingSession(read.ticket, at: Date()) else { return }
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            var copy = active
            guard copy.view(at: Date()) != nil else { throw CaptureSession.Failure.inactive }
            let bytes = try Self.readImage(from: read.url)
            try Task.checkCancellation()
            let observedAt = Date()
            let draft = try copy.recognizeImportedFrame(
                bytes, region: read.ticket.region, frameID: read.id, expectedVersion: read.ticket.version, at: observedAt
            )
            try Task.checkCancellation()
            guard copy.view(at: Date()) != nil else { throw CaptureSession.Failure.inactive }
            return (copy, draft, observedAt)
        }
        do {
            let (recognizedSession, draft, observedAt) = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            let now = Date()
            guard !Task.isCancelled, imageRead?.id == read.id,
                  var liveSession = matchingSession(read.ticket, at: now)
            else { return }
            try liveSession.validateRecognition(from: recognizedSession, at: now)
            guard !draft.messages.isEmpty else {
                status = "在所選範圍內沒有辨識出文字。"
                return
            }
            let selection = try draft.confirmWithCoverage(
                conversationID: active.conversationID, sessionID: active.id, version: active.version,
                draftVersion: 0, observedAt: observedAt, draft: ""
            )
            imagePreview = ImagePreview(
                ticket: read.ticket, selection: selection, recognizedSession: recognizedSession,
                previousSegment: liveSession.view(at: now)?.segments.last
            )
        } catch is CancellationError {
            return
        } catch CaptureSession.Failure.inactive {
            guard !Task.isCancelled, imageRead?.id == read.id,
                  matchingSession(read.ticket, at: Date()) != nil
            else { return }
            stop()
            status = "對話整理已結束。"
        } catch {
            guard !Task.isCancelled, imageRead?.id == read.id,
                  matchingSession(read.ticket, at: Date()) != nil
            else { return }
            if let parserError = error as? ContextParserError, case .emptyRegion = parserError {
                status = "自訂範圍太窄，請調大辨識範圍。"
            } else {
                status = "無法辨識這張截圖。請選擇 12 MB 以內的 PNG、JPEG 或 HEIC 圖片。"
            }
        }
    }

    private nonisolated static func readImage(from url: URL) throws -> Data {
        guard url.isFileURL, url.startAccessingSecurityScopedResource()
        else { throw ContextParserError.invalidFrame }
        defer { url.stopAccessingSecurityScopedResource() }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let bytes = try file.read(upToCount: ContextParser.maximumImportBytes + 1),
              (1...ContextParser.maximumImportBytes).contains(bytes.count)
        else { throw ContextParserError.invalidFrame }
        return bytes
    }

    private func appendImage(
        _ preview: ImagePreview, roomConfirmed: Bool, confirming overlap: CaptureSession.ConfirmedOverlap?
    ) -> Bool {
        let now = Date()
        guard roomConfirmed, imagePreview?.id == preview.id else { return false }
        guard matchingSession(preview.ticket, at: now) != nil else {
            imagePreview = nil
            status = "對話已變更或結束，請重新選擇截圖。"
            return false
        }
        do {
            var active = preview.recognizedSession
            try active.append(preview.selection.snapshot, coverage: preview.selection.coverage, confirming: overlap, at: now)
            imagePreview = nil
            session = active
            _ = refresh(at: now)
            status = overlap == nil ? "已將辨識內容另存為一段。" : "已將辨識內容接到上一段。"
            return true
        } catch CaptureSession.Failure.invalidOverlap {
            return false
        } catch {
            imagePreview = nil
            status = "無法加入這段辨識文字，請確認對話整理是否到期，以及訊息行數是否超過上限。"
            return false
        }
    }

    private func clearImageImport() {
        imageTicket = nil
        imageRead = nil
        imagePreview = nil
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
        let alignment = overlap.direction.map {
            CaptureSession.ConfirmedOverlap(expectedVersion: active.version, count: overlapCount, direction: $0)
        }
        do {
            try active.append(observation, confirming: alignment, at: now)
            session = active
            _ = refresh(at: now)
            input = ""
            isEnteringSegment = false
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
        guard sessionScope == nil || sessionScope == selectedScope,
              refresh(at: now), var active = session, active.id == change.sessionID
        else { return }
        let attribution = CaptureSession.Attribution(
            groupSender: change.author == .groupMember ? change.groupLabel : nil, quotedLineID: change.quotedLineID
        )
        do {
            try active.correct(message: change.id, text: change.text, speaker: change.author.speaker, attribution: attribution,
                               expectedVersion: change.version, at: now)
            session = active
            _ = refresh(at: now)
            status = ""
        } catch {
            status = "未能儲存修改，請重新開啟訊息後再試。"
        }
    }

    private func handOff(_ selection: ReplySelection) {
        guard scenePhase == .active, sessionScope == nil || sessionScope == selectedScope,
              refresh(at: Date()), session?.id == selection.sessionID, let current, current.version == selection.version,
              let segment = current.segments.first(where: { $0.id == selection.segmentID })
        else { return }
        let text = segment.lines.map(\.text).joined(separator: "\n")
        guard ManualSnapshot(text: text, createdAt: Date()).containsValidText else {
            status = "這段文字太長。請選較短的對話片段。"
            return
        }
        guard useForReply(text) else {
            status = "無法帶入這段對話，請再試一次。"
            return
        }
        stop()
        dismiss()
    }

    private func refresh(at now: Date) -> Bool {
        guard var active = session else { return false }
        guard let next = active.view(at: now) else {
            stop()
            status = "對話整理已結束。"
            return false
        }
        session = active
        if current != next { current = next }
        return true
    }

    private func stop() {
        clearImageImport()
        pendingReplySelection = nil
        imageRegionChoice = .wholeImage
        cropLeft = 0
        cropTop = 0
        cropRight = 100
        cropBottom = 100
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

    private struct ImagePicker: View {
        let ticket: ImageTicket
        let receive: (ImageTicket, Result<URL, Error>) -> Void
        @State private var isPresented = false

        var body: some View {
            Color.clear
                .allowsHitTesting(false)
                .task { isPresented = true }
                .fileImporter(
                    isPresented: $isPresented, allowedContentTypes: [.png, .jpeg, .heic],
                    allowsMultipleSelection: false
                ) { result in
                    receive(ticket, result.flatMap { urls in
                        guard urls.count == 1 else { return .failure(ContextParserError.invalidFrame) }
                        return .success(urls[0])
                    })
                } onCancellation: {
                    receive(ticket, .failure(CocoaError(.userCancelled)))
                }
        }
    }

    private struct ImageReview: View {
        @Environment(\.dismiss) private var dismiss
        @State private var roomConfirmed = false
        @State private var overlap = Overlap.separate
        @State private var overlapCount = 1
        @State private var overlapMismatch = false
        let preview: ImagePreview
        let append: (Bool, CaptureSession.ConfirmedOverlap?) -> Bool

        private var confirmedOverlap: CaptureSession.ConfirmedOverlap? {
            overlap.direction.map {
                CaptureSession.ConfirmedOverlap(expectedVersion: preview.ticket.version, count: overlapCount, direction: $0)
            }
        }

        private var coverageDescription: String {
            switch preview.ticket.region {
            case .wholeImage: "辨識範圍為整張截圖。"
            case .topHalf: "辨識範圍為截圖上半部。下半部未掃描。"
            case .bottomHalf: "辨識範圍為截圖下半部。上半部未掃描。"
            case .rectangle(let area):
                "辨識範圍為截圖從左 \(area.left)% 至 \(area.right)%、從上 \(area.top)% 至 \(area.bottom)%。其餘範圍未掃描。"
            }
        }

        var body: some View {
            NavigationStack {
                List {
                    Section {
                        Text(coverageDescription)
                            .font(.subheadline)
                            .accessibilityIdentifier("sessionImageCoverage")
                        LocalSessionView.continuityNotice(
                            for: preview.selection.coverage.gaps, identifier: "sessionImageContinuity"
                        )
                        Toggle("我確認這張截圖屬於目前對話", isOn: $roomConfirmed)
                            .accessibilityIdentifier("confirmSessionImageConversation")
                            .accessibilityHint("請和原始聊天核對。不確定時請取消。")
                        if let previous = preview.previousSegment {
                            overlapControls(previous: previous, captured: preview.selection.snapshot.messages)
                        }
                        ForEach(preview.selection.snapshot.messages.indices, id: \.self) { index in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(LocalSessionView.certaintyLabel(preview.selection.coverage.observations[index].certainty))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Text(preview.selection.snapshot.messages[index].text)
                            }
                            .privacySensitive()
                        }
                    } header: {
                        Text("本機辨識結果")
                            .accessibilityIdentifier("sessionImagePreview")
                    } footer: {
                        Text("截圖可能缺少前後訊息。說話者保留未指定，加入後可點選訊息更正。")
                    }
                }
                .navigationTitle("預覽截圖文字")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { dismiss() }
                            .accessibilityIdentifier("cancelSessionImage")
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(overlap == .separate ? "另存一段" : "確認重疊並加入") {
                            overlapMismatch = !append(roomConfirmed, confirmedOverlap)
                        }
                        .disabled(!roomConfirmed)
                        .accessibilityIdentifier("appendSessionImage")
                    }
                }
                .onChange(of: overlap) { overlapMismatch = false }
                .onChange(of: overlapCount) { overlapMismatch = false }
            }
        }

        @ViewBuilder
        private func overlapControls(previous: CaptureSession.Segment, captured: [ContextMessage]) -> some View {
            Picker("和上一段的重疊方式", selection: $overlap) {
                ForEach(Overlap.allCases) { Text($0.rawValue).tag($0) }
            }
            .accessibilityIdentifier("sessionImageOverlapMode")
            .accessibilityValue(overlap.rawValue)
            if let ranges = confirmedOverlap?.ranges(storedCount: previous.lines.count, capturedCount: captured.count) {
                let maximum = min(previous.lines.count, captured.count)
                if maximum > 1 {
                    Stepper("重疊 \(overlapCount) 行", value: $overlapCount, in: 1...maximum)
                        .accessibilityIdentifier("sessionImageOverlapCount")
                }
                Text("請核對原對話，確認兩邊是同一則訊息。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                ForEach(0..<ranges.stored.count, id: \.self) { index in
                    let storedIndex = ranges.stored.lowerBound + index
                    let capturedIndex = ranges.captured.lowerBound + index
                    let stored = previous.lines[storedIndex]
                    let incoming = captured[capturedIndex]
                    VStack(alignment: .leading, spacing: 8) {
                        boundaryLine(stored.text, source: "上一段", position: storedIndex,
                                     speaker: stored.attribution.groupSender ?? LocalSessionView.speakerLabel(stored.speaker))
                            .accessibilityIdentifier("sessionImageOverlapStored\(index)")
                        boundaryLine(incoming.text, source: "這張截圖", position: capturedIndex,
                                     speaker: LocalSessionView.speakerLabel(incoming.speaker))
                            .accessibilityIdentifier("sessionImageOverlapCaptured\(index)")
                    }
                }
                if overlapMismatch {
                    Text("兩邊的文字或說話者不同。請調整順序或行數，或另存一段。")
                        .accessibilityIdentifier("sessionImageOverlapMismatch")
                }
            }
        }

        private func boundaryLine(_ text: String, source: String, position: Int, speaker: String) -> some View {
            let heading = "\(source) · 第 \(position + 1) 則 · \(speaker)"
            return VStack(alignment: .leading, spacing: 4) {
                Text(heading)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(text)
            }
            .privacySensitive()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: "\(heading)，\(text)"))
        }
    }

    private struct CorrectionForm: View {
        @Environment(\.dismiss) private var dismiss
        @State var correction: Correction
        let save: (Correction) -> Void

        var body: some View {
            NavigationStack {
                Form {
                    TextField("訊息", text: $correction.text, axis: .vertical)
                    Picker("說話者", selection: $correction.author) {
                        Text(LocalSessionView.speakerLabel(.unknown)).tag(Correction.Author.direct(.unknown))
                        Text(LocalSessionView.speakerLabel(.me)).tag(Correction.Author.direct(.me))
                        Text(LocalSessionView.speakerLabel(.other)).tag(Correction.Author.direct(.other))
                        Text("群組成員").tag(Correction.Author.groupMember)
                    }
                    .accessibilityIdentifier("sessionCorrectionSpeaker")
                    if correction.author == .groupMember {
                        TextField("群組成員暱稱", text: $correction.groupSender)
                            .privacySensitive()
                            .accessibilityIdentifier("sessionGroupSender")
                    }
                    if !correction.earlierLines.isEmpty {
                        Picker("引用先前訊息", selection: $correction.quotedLineID) {
                            Text("不引用").tag(nil as UUID?)
                            ForEach(Array(correction.earlierLines.enumerated()), id: \.element.id) { position, line in
                                Text("第 \(position + 1) 則｜\(line.text)")
                                    .lineLimit(2)
                                    .privacySensitive()
                                    .tag(line.id as UUID?)
                            }
                        }
                        .pickerStyle(.navigationLink)
                        .accessibilityIdentifier("sessionQuoteTarget")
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
                        .disabled(correction.author == .groupMember && correction.groupLabel.isEmpty)
                        .accessibilityIdentifier("saveSessionCorrection")
                    }
                }
            }
        }
    }
}
