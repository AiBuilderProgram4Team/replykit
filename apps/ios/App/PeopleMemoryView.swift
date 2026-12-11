import Foundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct PeopleMemoryView: View {
    @AppStorage("localMemoryOwner") private var ownerID = ""
    @AppStorage(LocalMemoryView.selectedConversationKey) private var selectedConversation = ""
    @Environment(\.scenePhase) private var scenePhase
    @State private var people: [LocalPerson] = []
    @State private var name = ""
    @State private var adding = false
    @State private var unavailable = false

    var body: some View {
        List {
            Section {
                if people.isEmpty { Text("新增對象後，可以把對話片段整理到該對象的本機記憶。") }
                ForEach(people) { person in
                    NavigationLink {
                        PersonMemoryView(person: person, displayName: person.label(in: people))
                    } label: {
                        Label(person.label(in: people), systemImage: "person.crop.circle")
                            .privacySensitive()
                    }
                }
            }
            Section {
                if let recent = UUID(uuidString: selectedConversation) {
                    NavigationLink {
                        LocalMemoryView()
                    } label: {
                        LabeledContent("上次開啟的對話", value: String(recent.uuidString.prefix(8)))
                    }
                    .accessibilityIdentifier("workspacePeopleRecent")
                }
                NavigationLink("管理本機對話") { LocalMemoryView() }
                    .accessibilityIdentifier("workspacePeopleManage")
            }
            if unavailable { Text("本機記憶暫時無法開啟。") }
        }
        .navigationTitle("對象")
        .toolbar {
            Button("新增對象", systemImage: "person.badge.plus") { adding = true }
                .accessibilityIdentifier("addLocalPerson")
        }
        .alert("新增對象", isPresented: $adding) {
            TextField("稱呼", text: $name).accessibilityIdentifier("localPersonName")
            Button("新增", action: addPerson).disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("取消", role: .cancel) { name = "" }
        } message: {
            Text("使用你能辨識的稱呼。資料只保存在這台裝置。")
        }
        .onAppear(perform: reload)
        .onChange(of: ownerID) { reload() }
        .onChange(of: scenePhase) {
            if scenePhase == .active { reload() } else { people = [] }
        }
    }

    private func addPerson() {
        let owner = UUID(uuidString: ownerID) ?? UUID()
        do {
            guard let store = try LocalMemoryPersistence.open(creating: true) else { return }
            _ = try store.createPerson(name, ownerID: owner)
            ownerID = owner.uuidString
            name = ""
            reload()
        } catch {
            unavailable = true
        }
    }

    private func reload() {
        LocalMemoryPersistence.refreshScreenshotPeople()
        do {
            let owner = UserDefaults.standard.string(forKey: "localMemoryOwner").flatMap(UUID.init(uuidString:))
            people = try owner.flatMap { owner in
                try LocalMemoryPersistence.open()?.people(ownerID: owner)
            } ?? []
            unavailable = false
        } catch {
            people = []
            unavailable = true
        }
    }
}

struct ConfirmedMemoryPicker: View {
    let owner: UUID
    let select: (LocalPerson, String, PersonMemoryObservationReview) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var people: [LocalPerson] = []
    @State private var loadFailed = false

    var body: some View {
        NavigationStack {
            List {
                if people.isEmpty {
                    Text(loadFailed ? "暫時無法開啟本機記憶。" : "目前沒有可選擇的對象。")
                }
                ForEach(people) { person in
                    let name = person.label(in: people)
                    NavigationLink {
                        ConfirmedMemoryChoices(person: person, displayName: name, select: select)
                    } label: {
                        Text(name).privacySensitive()
                    }
                }
            }
            .navigationTitle("選擇目前對話的對象")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("取消") { dismiss() } }
            .task {
                do { people = try LocalMemoryPersistence.open()?.people(ownerID: owner) ?? [] }
                catch { loadFailed = true }
            }
        }
    }
}

private struct ConfirmedMemoryChoices: View {
    let person: LocalPerson
    let displayName: String
    let select: (LocalPerson, String, PersonMemoryObservationReview) -> Void
    @State private var entries: [PersonMemoryMatch] = []
    @State private var next: PersonMemoryPage.Cursor?
    @State private var expiry: Date?
    @State private var unavailable = false

    var body: some View {
        List {
            Section {
                ForEach(entries) { entry in
                    ForEach(Array(entry.observations.enumerated()), id: \.offset) { _, match in
                        if let review = match.review, let confirmedAt = match.confirmedAt {
                            Button { select(person, displayName, review) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(match.observation.summary)
                                    Text(match.observation.quotation)
                                    Text(entry.source.referenceTitle)
                                    Text(entry.recordedAt, format: .dateTime.year().month().day())
                                    Text("已確認於 \(confirmedAt.formatted(date: .abbreviated, time: .shortened))")
                                }
                                .font(.subheadline)
                                .privacySensitive()
                            }
                            .accessibilityIdentifier("useConfirmedMemory")
                        }
                    }
                }
                if let next {
                    Button("載入更早的紀錄") { load(after: next) }
                } else if entries.isEmpty {
                    Text(unavailable ? "已無法讀取此對象的記憶。" : "此對象目前沒有已確認的記憶。")
                }
            } header: {
                Text("選擇一筆你願意在這段對話中參考的記憶")
            }
        }
        .navigationTitle(displayName)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { load(after: nil) }
        .task(id: expiry) {
            guard let expiry else { return }
            do { try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow))) }
            catch { return }
            entries = []
            next = nil
        }
    }

    private func load(after cursor: PersonMemoryPage.Cursor?) {
        do {
            let now = Date()
            guard let store = try LocalMemoryPersistence.open(),
                  let consent = try store.activeConsent(for: person.scope, at: now),
                  let query = PersonMemoryQuery(keyword: "", category: nil, confirmedOnly: true) else {
                entries = []
                next = nil
                return
            }
            let page = try store.searchPersonMemory(query, for: person, at: now, after: cursor)
            if cursor == nil { entries = [] }
            entries.append(contentsOf: page.entries)
            next = page.next
            expiry = consent.expiresAt
            unavailable = false
        } catch {
            entries = []
            next = nil
            unavailable = true
        }
    }
}

private struct PersonMemoryView: View {
    @AppStorage("localMemoryOwner") private var ownerID = ""
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @State var person: LocalPerson
    let displayName: String
    @State private var entries: [PersonMemoryMatch] = []
    @State private var nextMemoryPage: PersonMemoryPage.Cursor?
    @State private var searchText = ""
    @State private var submittedKeyword = ""
    @State private var searchError: String?
    @State private var consent: PreferenceConsent?
    @State private var memoryExpiry: Date?
    @State private var input = ""
    @State private var source: PersonMemory.Source = .text
    @State private var stagedSource: ManualSnapshot?
    @State private var importing = false
    @State private var photo: PhotosPickerItem?
    @State private var reading: Task<Void, Never>?
    @State private var organizing: Task<Void, Never>?
    @State private var status: String?
    @State private var confirmRemove = false
    @State private var fileExport = MemoryFileExportState()
    @State private var filter: MemoryObservation.Category?
    @State private var confirmedMemoryOnly = false
    @State private var reviewRequest: PersonMemoryReviewRequest?
    @FocusState private var editing: Bool
    @FocusState private var searching: Bool

    var body: some View {
        Form {
            Section("本機記憶") {
                Toggle("從已確認的片段自動整理記憶", isOn: Binding(
                    get: { consent != nil && person.organizesMemory },
                    set: { update(organizes: $0, copies: consent != nil && person.savesCopies) }
                )).accessibilityIdentifier("organizePersonMemory")
                Toggle("儲存已複製的回覆", isOn: Binding(
                    get: { consent != nil && person.savesCopies },
                    set: { update(organizes: consent != nil && person.organizesMemory, copies: $0) }
                ))
                if let memoryExpiry {
                    Text("可在 \(memoryExpiry.formatted(date: .abbreviated, time: .shortened)) 前存取。")
                }
                Text("開啟後可在截圖分享面板選擇此對象，並授權本機保存七天。模型整理會附上引用文字，並標記為待確認。")
                    .foregroundStyle(.secondary)
            }
            if consent != nil && person.organizesMemory {
                Section("從對話整理") {
                    PhotosPicker(selection: $photo, matching: .images) {
                        Label("從照片選擇截圖", systemImage: "photo")
                    }
                    .disabled(reading != nil || organizing != nil)
                    Button("從檔案匯入截圖", systemImage: "folder") { importing = true }
                        .disabled(reading != nil || organizing != nil)
                        .accessibilityIdentifier("personMemoryImportImage")
                        .fileImporter(isPresented: $importing, allowedContentTypes: [.image], onCompletion: importImage)
                    Button("帶入助理已確認的片段", action: useStagedText)
                        .disabled(reading != nil || organizing != nil)
                    TextField("貼上或核對聊天文字", text: $input, axis: .vertical)
                        .lineLimit(3...8)
                        .focused($editing)
                        .privacySensitive()
                        .disabled(reading != nil || organizing != nil)
                        .accessibilityIdentifier("personMemoryInput")
                    if reading != nil { ProgressView("正在辨識截圖") }
                    if organizing != nil {
                        ProgressView("正在整理並儲存")
                        Button("取消整理", action: cancel)
                    } else {
                        Button("確認片段屬於此對象並整理", action: organize)
                            .disabled(!validInput || reading != nil)
                    }
                }
            }
            if let status { Text(status).accessibilityIdentifier("personMemoryStatus") }
            memorySection
            if memoryExpiry != nil {
                Section("匯出") {
                    Button("匯出此對象的對話紀錄", action: requestExport)
                        .disabled(fileExport.isBusy)
                        .accessibilityIdentifier("exportPersonMemory")
                    fileExport.statusView
                }
            }
            Button("移除此對象及其記憶", role: .destructive) { confirmRemove = true }
        }
        .navigationTitle(displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if editing {
                    Button("完成編輯", systemImage: "keyboard.chevron.compact.down") { editing = false }
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("personMemoryFinishEditing")
                }
            }
        }
        .modifier(MemoryFileExport(state: $fileExport, canConfirm: canConfirmExport, inScope: isExportInScope))
        .sheet(item: $reviewRequest) { request in
            PersonMemoryReviewView(person: person, request: request)
        }
        .onAppear(perform: reload)
        .onDisappear {
            fileExport.clear()
            clearPrivateViewState()
        }
        .onChange(of: scenePhase) {
            if scenePhase == .active {
                reload()
            } else {
                if scenePhase == .background { fileExport.clear() }
                clearPrivateViewState()
            }
        }
        .onChange(of: ownerID) {
            fileExport.clear()
            clearPrivateViewState()
            reload()
        }
        .onChange(of: filter) { loadMemory() }
        .onChange(of: confirmedMemoryOnly) { loadMemory() }
        .task(id: memoryExpiry) {
            guard let memoryExpiry else { return }
            do { try await Task.sleep(for: .seconds(max(0, memoryExpiry.timeIntervalSinceNow))) }
            catch { return }
            fileExport.clear()
            clearPrivateViewState()
            reload()
        }
        .onChange(of: photo) {
            guard let selected = photo else { return }
            photo = nil
            recognizeImage {
                guard let image = try await selected.loadTransferable(type: MemoryImage.self) else {
                    throw ContextParserError.invalidFrame
                }
                return image.bytes
            }
        }
        .confirmationDialog("移除此對象及其記憶？", isPresented: $confirmRemove) {
            Button("移除", role: .destructive, action: remove)
        }
    }

    private func requestExport() {
        guard scenePhase == .active, UUID(uuidString: ownerID) == person.scope.ownerID else { return }
        do {
            guard let store = try LocalMemoryPersistence.open(),
                  let consent = try store.activeConsent(for: person.scope, at: Date()) else { return }
            fileExport.prepare(.person(person, consent, displayName: displayName))
        } catch {
            status = "目前無法讀取本機記憶。"
        }
    }

    private func isExportInScope(_ contents: MemoryFileExportState.Contents) -> Bool {
        guard case .person(let selected, _, _) = contents else { return false }
        return selected == person && selected.scope.ownerID == UUID(uuidString: ownerID)
    }

    private func canConfirmExport(_ contents: MemoryFileExportState.Contents) -> Bool {
        isExportInScope(contents) && memoryExpiry == contents.consent.expiresAt
    }

    private var validInput: Bool {
        !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && input.utf8.count <= 2_800
    }

    private var memorySection: some View {
        Section(isFilteringMemory ? "搜尋結果" : "對話紀錄") {
            if memoryExpiry != nil {
                TextField("搜尋已儲存的文字、摘要或引用", text: $searchText)
                    .focused($searching)
                    .privacySensitive()
                    .submitLabel(.search)
                    .onSubmit(submitSearch)
                    .accessibilityIdentifier("personMemorySearchQuery")
                Button("搜尋本機紀錄", systemImage: "magnifyingglass", action: submitSearch)
                    .disabled(searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("personMemorySubmitSearch")
                if !searchText.isEmpty || isFilteringMemory {
                    Button("清除搜尋與分類") {
                        clearSearch()
                        loadMemory()
                    }
                    .accessibilityIdentifier("personMemoryClearSearch")
                }
                Picker("分類", selection: $filter) {
                    Text("全部").tag(nil as MemoryObservation.Category?)
                    ForEach(MemoryObservation.Category.allCases, id: \.self) { category in
                        Text(category.title).tag(Optional(category))
                    }
                }
                Toggle("只看已確認的整理項目", isOn: $confirmedMemoryOnly)
                    .accessibilityIdentifier("personMemoryConfirmedOnly")
                if filter != .copiedReply {
                    Button(filter == nil ? "回顧全部已保存的對話" : "回顧這個分類", systemImage: "text.magnifyingglass") {
                        reviewRequest = .init(selection: filter.map(PersonMemoryReviewSnapshot.Selection.category) ?? .all)
                    }
                    .accessibilityIdentifier("personMemoryReview")
                }
            }
            if let searchError {
                Text(searchError).foregroundStyle(.secondary)
            } else if entries.isEmpty {
                let emptyState = if nextMemoryPage != nil {
                    "最近這批紀錄沒有符合的結果。"
                } else if isFilteringMemory {
                    "沒有符合的對話紀錄。"
                } else {
                    "目前沒有本機紀錄。"
                }
                Text(emptyState).accessibilityIdentifier("personMemoryEmpty")
            }
            ForEach(entries) { entry in
                if let first = entry.observations.first {
                    DisclosureGroup {
                        ForEach(Array(entry.observations.enumerated()), id: \.offset) { _, match in
                            let observation = match.observation
                            VStack(alignment: .leading, spacing: 4) {
                                Text(observation.category.title).font(.caption).foregroundStyle(.secondary)
                                Text(observation.summary)
                                if !observation.quotation.isEmpty {
                                    Text("引用：\(observation.quotation)").font(.footnote).foregroundStyle(.secondary)
                                }
                                if let review = match.review {
                                    if let confirmedAt = match.confirmedAt {
                                        Text("已確認 · \(confirmedAt.formatted(date: .abbreviated, time: .shortened))")
                                            .font(.caption).foregroundStyle(.secondary)
                                    } else {
                                        Text("待確認").font(.caption).foregroundStyle(.secondary)
                                    }
                                    let isConfirmed = match.confirmedAt != nil
                                    Button(isConfirmed ? "取消這項確認" : "確認此項記憶") {
                                        changeConfirmation(!isConfirmed, review: review)
                                    }
                                    .buttonStyle(.borderless)
                                    .accessibilityIdentifier(isConfirmed ? "personMemoryUndoConfirmation" : "personMemoryConfirmObservation")
                                }
                            }
                            .privacySensitive()
                        }
                        if entry.source == .confirmedScreenshot || entry.observations.contains(where: { $0.confirmedAt != nil }) {
                            Button("回顧這筆紀錄", systemImage: "text.magnifyingglass") {
                                reviewRequest = .init(selection: .record(entry.id))
                            }
                            .accessibilityIdentifier("personMemoryReviewRecord")
                        }
                        Button("刪除此筆紀錄", role: .destructive) { forget(entry.id) }
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(first.field == .quotation ? first.observation.quotation : first.observation.summary)
                                .lineLimit(2).privacySensitive()
                            if first.field == .quotation {
                                Text("符合引用").font(.caption).foregroundStyle(.secondary)
                            }
                            Text("\(entry.source.title) · \(entry.recordedAt.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("personMemoryEntry")
                }
            }
            if nextMemoryPage != nil {
                Button("繼續查找較早的紀錄") { loadMemory(appending: true) }
            }
        }
    }

    private var isFilteringMemory: Bool { !submittedKeyword.isEmpty || filter != nil || confirmedMemoryOnly }

    private func submitSearch() {
        guard let query = PersonMemoryQuery(keyword: searchText, category: filter, confirmedOnly: confirmedMemoryOnly) else {
            entries = []
            nextMemoryPage = nil
            searchError = "請縮短關鍵字，並移除換行或控制字元。"
            return
        }
        submittedKeyword = query.keyword
        searching = false
        loadMemory()
    }

    private func loadMemory(appending: Bool = false) {
        let now = Date()
        do {
            guard scenePhase == .active, let memoryExpiry, now < memoryExpiry,
                  let query = PersonMemoryQuery(keyword: submittedKeyword, category: filter, confirmedOnly: confirmedMemoryOnly),
                  UUID(uuidString: ownerID) == person.scope.ownerID,
                  let store = try LocalMemoryPersistence.open(),
                  try store.activeConsent(for: person.scope, at: now)?.expiresAt == memoryExpiry else {
                self.consent = nil
                self.memoryExpiry = nil
                clearSearch()
                return
            }
            let page = try store.searchPersonMemory(query, for: person, at: now, after: appending ? nextMemoryPage : nil)
            entries = appending ? entries + page.entries : page.entries
            nextMemoryPage = page.next
            searchError = nil
        } catch {
            entries = []
            nextMemoryPage = nil
            searchError = "目前無法讀取本機記憶，請重新開啟對象。"
        }
    }

    private func reload() {
        LocalMemoryPersistence.refreshScreenshotPeople()
        do {
            guard UUID(uuidString: ownerID) == person.scope.ownerID,
                  let store = try LocalMemoryPersistence.open(),
                  let current = try store.people(ownerID: person.scope.ownerID).first(where: { $0.id == person.id }) else {
                clearPrivateViewState()
                dismiss()
                return
            }
            let now = Date()
            try store.purgeExpired(at: now)
            person = current
            consent = try store.personConsent(for: current, at: now)
            memoryExpiry = try store.activeConsent(for: current.scope, at: now)?.expiresAt
            loadMemory()
        } catch {
            consent = nil
            memoryExpiry = nil
            clearSearch()
            status = "目前無法讀取本機記憶。"
        }
    }

    private func update(organizes: Bool, copies: Bool) {
        cancel()
        do {
            guard let store = try LocalMemoryPersistence.open() else { return }
            person = try store.updatePerson(person, organizesMemory: organizes, savesCopies: copies, at: Date())
            status = nil
            reload()
        } catch {
            status = "權限沒有變更，請重試。"
        }
    }

    private func useStagedText() {
        guard let snapshot = try? SnapshotStore.appGroupStore()?.read(at: Date()) else {
            status = "助理沒有仍有效的已確認片段。"
            return
        }
        input = snapshot.text
        source = .text
        stagedSource = snapshot
        status = nil
    }

    private func importImage(_ result: Result<URL, any Error>) {
        guard let url = try? result.get() else { return }
        recognizeImage {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            return try MemoryImage.read(url)
        }
    }

    private func recognizeImage(_ load: @escaping @Sendable () async throws -> Data) {
        guard scenePhase == .active, consent != nil, person.organizesMemory else { return }
        cancel()
        input = ""
        let worker = Task.detached(priority: .userInitiated) {
            let image = try await load()
            try Task.checkCancellation()
            let frame = try ContextParser.prepareImportedImage(image, region: .wholeImage)
            return try ContextParser.recognizeImportedImage(frame).map(\.text).joined(separator: "\n")
        }
        reading = Task {
            defer { if !Task.isCancelled { reading = nil } }
            do {
                let text = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                try Task.checkCancellation()
                guard !text.isEmpty else { throw LocalPreferenceStore.StoreError.invalidInput }
                source = .imageText
                stagedSource = nil
                input = text
                status = text.utf8.count > 2_800 ? "請刪去不相關內容，再確認這段文字。" : "核對辨識的文字和對象後即可整理。"
            } catch is CancellationError {} catch {
                if !Task.isCancelled { status = "無法辨識這張圖，請改用較清楚的截圖或貼上文字。" }
            }
        }
    }

    private func organize() {
        guard validInput, scenePhase == .active, let consent, person.organizesMemory,
              sourceIsCurrent(),
              (try? LocalMemoryPersistence.open()?.personConsent(for: person, at: Date())) == consent else {
            status = "片段或記憶授權已失效，請重新確認。"
            return
        }
        let id = UUID()
        let target = person
        let text = input
        let origin = source
        editing = false
        status = nil
        organizing = Task {
            defer { if !Task.isCancelled { organizing = nil } }
            do {
                let observations = try await PersonMemoryModel.organize(text)
                try Task.checkCancellation()
                guard scenePhase == .active, person == target, input == text,
                      sourceIsCurrent(),
                      let store = try LocalMemoryPersistence.open() else { return }
                guard !observations.isEmpty else {
                    status = "片段中沒有找到適合保存且能引用的內容。"
                    return
                }
                try store.saveOrganizedMemory(id, source: origin, text: text, observations: observations,
                                              for: target, consent: consent, at: Date())
                input = ""
                source = .text
                stagedSource = nil
                status = "已整理到 \(target.name) 的本機紀錄。"
                reload()
            } catch is CancellationError {} catch PersonMemoryModel.Failure.unavailable {
                status = "此裝置目前無法執行 Apple Intelligence 的本機模型。"
            } catch {
                status = "無法完成整理。請縮短片段或重新確認對象。"
            }
        }
    }

    private func forget(_ id: UUID) {
        do {
            try LocalMemoryPersistence.open()?.forgetPersonMemory(id, for: person, at: Date())
            reload()
        } catch { status = "無法刪除這筆紀錄。" }
    }

    private func changeConfirmation(_ confirmed: Bool, review: PersonMemoryObservationReview) {
        do {
            guard scenePhase == .active, UUID(uuidString: ownerID) == person.scope.ownerID,
                  let store = try LocalMemoryPersistence.open() else { return }
            try store.setPersonObservationConfirmation(confirmed, reviewing: review, for: person, at: Date())
            status = nil
            reload()
        } catch {
            reload()
            status = "確認狀態沒有變更，請重新核對這項記憶。"
        }
    }

    private func sourceIsCurrent() -> Bool {
        guard let stagedSource else { return true }
        return (try? SnapshotStore.appGroupStore()?.read(at: Date())) == stagedSource
    }

    private func remove() {
        do {
            try LocalMemoryPersistence.open()?.removePerson(person)
            LocalMemoryPersistence.refreshScreenshotPeople()
            dismiss()
        } catch { status = "無法移除此對象。" }
    }

    private func cancel() {
        reading?.cancel()
        reading = nil
        organizing?.cancel()
        organizing = nil
    }

    private func clearTransient() {
        cancel()
        input = ""
        source = .text
        stagedSource = nil
        status = nil
    }

    private func clearSearch() {
        searchText = ""
        submittedKeyword = ""
        filter = nil
        confirmedMemoryOnly = false
        entries = []
        nextMemoryPage = nil
        searchError = nil
        searching = false
    }

    private func clearPrivateViewState() {
        reviewRequest = nil
        clearTransient()
        clearSearch()
    }
}

private struct PersonMemoryReviewRequest: Identifiable {
    let id = UUID()
    let selection: PersonMemoryReviewSnapshot.Selection
}

private struct PersonMemoryReviewView: View {
    private struct Review {
        enum Engine {
            case onDevice
            #if DEBUG
            case managed
            #endif

            var title: String {
                switch self {
                case .onDevice: "本機 AI 回顧"
                #if DEBUG
                case .managed: "代管 AI 回顧"
                #endif
                }
            }
        }

        let snapshot: PersonMemoryReviewSnapshot
        let output: PersonMemoryReviewOutput
        let engine: Engine
    }

    private struct OpenedSource: Equatable {
        let finding: Int
        let number: Int
    }

    #if DEBUG
    private struct ManagedPreview: Identifiable {
        let id = UUID()
        let snapshot: PersonMemoryReviewSnapshot
        let session: ManagedScreenshotSession
        let sources: [PersonMemoryReviewInput.Source]
    }

    @State private var managedPreview: ManagedPreview?
    @State private var managedAvailable = false
    #endif

    let person: LocalPerson
    let request: PersonMemoryReviewRequest
    @AppStorage("localMemoryOwner") private var ownerID = ""
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var worker: Task<Void, Never>?
    @State private var review: Review?
    @State private var status: String?
    @State private var openedSource: OpenedSource?

    var body: some View {
        NavigationStack {
            List {
                Section(scopeTitle) {
                    Text("從已保存的片段和已確認的引文，整理對話中的安排、溝通偏好和界線。")
                    Text("結果只暫時顯示。")
                        .foregroundStyle(.secondary)
                    Button("用 Apple 裝置端模型回顧", systemImage: "text.magnifyingglass", action: analyze)
                        .disabled(worker != nil)
                        .accessibilityIdentifier("personMemoryAnalyzeReview")
                    #if DEBUG
                    if managedAvailable {
                        Button("用代管 AI 回顧", systemImage: "cloud", action: prepareManagedReview)
                            .disabled(worker != nil)
                            .accessibilityIdentifier("personMemoryManagedReview")
                    }
                    #endif
                    if worker != nil {
                        ProgressView("正在回顧互動")
                        Button("取消分析") { worker?.cancel() }
                    }
                    if let status { Text(status).accessibilityIdentifier("personMemoryReviewStatus") }
                }
                if let review {
                    coverageSection(review.snapshot)
                    Section(review.engine.title) {
                        if review.output.findings.isEmpty {
                            Text("這些資料還不足以整理出有來源的觀察。")
                                .accessibilityIdentifier("personMemoryReviewInsufficientEvidence")
                        }
                        ForEach(Array(review.output.findings.enumerated()), id: \.offset) { index, finding in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(finding.topic.title)
                                    .font(.caption).foregroundStyle(.secondary)
                                Text(finding.statement)
                                    .accessibilityLabel("來源原文：\(finding.statement)")
                                ForEach(finding.evidenceNumbers, id: \.self) { number in
                                    let selection = OpenedSource(finding: index, number: number)
                                    Button {
                                        showSource(selection, from: review.snapshot)
                                    } label: {
                                        Text(openedSource == selection ? "收起來源 \(number)" : "查看來源 \(number)")
                                            .frame(minHeight: 44, alignment: .leading)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.borderless)
                                    .accessibilityIdentifier("personMemoryReviewSource\(number)")
                                    if openedSource == selection {
                                        let source = review.snapshot.evidence[number - 1]
                                        Text(source.source.referenceTitle).font(.caption)
                                        Text("保存於 \(source.recordedAt.formatted(date: .abbreviated, time: .shortened))")
                                            .font(.caption).foregroundStyle(.secondary)
                                        Text(source.text)
                                            .accessibilityIdentifier("personMemoryReviewSourceText")
                                    }
                                }
                            }
                            .privacySensitive()
                        }
                    }
                }
            }
            .navigationTitle("互動回顧")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("關閉") { dismiss() } }
        }
        #if DEBUG
        .onAppear(perform: checkManagedAvailability)
        .sheet(item: $managedPreview, content: managedConfirmation)
        #endif
        .onDisappear(perform: clear)
        .onChange(of: scenePhase) { if scenePhase != .active { closeReview() } }
        .onChange(of: ownerID) { closeReview() }
        .task(id: review?.snapshot.expiresAt) {
            guard let expiresAt = review?.snapshot.expiresAt else { return }
            do { try await Task.sleep(for: .seconds(max(0, expiresAt.timeIntervalSinceNow))) }
            catch { return }
            closeReview()
        }
    }

    private var scopeTitle: String {
        switch request.selection {
        case .all: "這個對象的全部記憶"
        case .category(let category): category.title
        case .record: "這筆已保存的紀錄"
        }
    }

    private func coverageSection(_ snapshot: PersonMemoryReviewSnapshot) -> some View {
        Section("涵蓋範圍") {
            let excerpts = snapshot.evidence.filter { $0.observationPosition == nil }.count
            Text("\(excerpts) 筆已保存的片段・\(snapshot.evidence.count - excerpts) 條已確認的引文")
            if let first = snapshot.evidence.first, let last = snapshot.evidence.last {
                Text("保存日期 \(first.recordedAt.formatted(date: .abbreviated, time: .omitted)) 至 \(last.recordedAt.formatted(date: .abbreviated, time: .omitted))")
            }
            Text("範圍限於這台裝置已保存的內容，可能只涵蓋部分對話。")
                .foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("personMemoryReviewCoverage")
    }

    private func currentStore() throws -> LocalPreferenceStore {
        guard scenePhase == .active, person.scope.ownerID == UUID(uuidString: ownerID),
              let store = try LocalMemoryPersistence.open() else { throw LocalPreferenceStore.StoreError.inactiveConsent }
        return store
    }

    private func analyze() {
        guard worker == nil else { return }
        review = nil
        openedSource = nil
        status = nil
        worker = Task {
            defer { worker = nil }
            do {
                let snapshot = try currentStore().preparePersonMemoryReview(request.selection, for: person, at: Date())
                let output = try await PersonMemoryReviewModel.review(snapshot.evidence)
                try Task.checkCancellation()
                try currentStore().validatePersonMemoryReview(snapshot, for: person, at: Date())
                review = .init(snapshot: snapshot, output: output, engine: .onDevice)
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { status = reviewErrorMessage(error) }
            }
        }
    }

    #if DEBUG
    private func checkManagedAvailability() {
        let now = Date()
        managedAvailable = ManagedScreenshotSession.provisioned(at: now)?.authorization.memoryReview == true
            || ManagedScreenshotSession.supportsMemoryReviewRenewal(at: now)
    }

    private func prepareManagedReview() {
        guard worker == nil else { return }
        status = nil
        worker = Task {
            defer { worker = nil }
            do {
                let snapshot = try currentStore().preparePersonMemoryReview(request.selection, for: person, at: Date())
                let sources = try PersonMemoryReviewModel.sources(from: snapshot.evidence)
                try ManagedScreenshotSession.validateMemoryReviewSources(sources)
                let now = Date()
                if ManagedScreenshotSession.provisioned(at: now)?.authorization.memoryReview != true,
                   ManagedScreenshotSession.supportsMemoryReviewRenewal(at: now) {
                    try await ManagedScreenshotSession.renew()
                }
                try Task.checkCancellation()
                guard let session = ManagedScreenshotSession.provisioned(at: Date()), session.authorization.memoryReview else {
                    throw ManagedScreenshotSession.Failure.invalidScope
                }
                try currentStore().validatePersonMemoryReview(snapshot, for: person, at: Date())
                managedPreview = .init(snapshot: snapshot, session: session, sources: sources)
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { status = managedReviewErrorMessage(error) }
            }
        }
    }

    private func managedConfirmation(_ preview: ManagedPreview) -> some View {
        NavigationStack {
            List {
                Section(scopeTitle) {
                    Text("這次會把下列原文交給 ReplyKit 代管服務，再由 OpenRouter 分析。原文內的稱呼也會一起傳送。結果只暫時顯示。")
                        .accessibilityIdentifier("personMemoryManagedDisclosure")
                }
                Section("將送出的文字") {
                    ForEach(Array(preview.sources.enumerated()), id: \.offset) { _, source in
                        Text(source.text)
                            .textSelection(.enabled)
                            .privacySensitive()
                            .accessibilityIdentifier("personMemoryManagedPreviewText")
                    }
                }
            }
            .navigationTitle("確認代管分析")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", role: .cancel) { managedPreview = nil }
                        .accessibilityIdentifier("personMemoryManagedCancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("確認送出") { confirmManagedReview(preview) }
                        .accessibilityIdentifier("personMemoryManagedConfirm")
                }
            }
        }
    }

    private func confirmManagedReview(_ preview: ManagedPreview) {
        guard worker == nil, managedPreview?.id == preview.id else { return }
        managedPreview = nil
        review = nil
        openedSource = nil
        status = nil
        worker = Task {
            defer { worker = nil }
            do {
                let session = try currentManagedSession(for: preview)
                let output = try await session.memoryReview(id: preview.id, sources: preview.sources) { @MainActor in
                    (try? currentManagedSession(for: preview)) != nil
                }
                try Task.checkCancellation()
                _ = try currentManagedSession(for: preview)
                review = .init(snapshot: preview.snapshot, output: output, engine: .managed)
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { status = managedReviewErrorMessage(error) }
            }
        }
    }

    private func currentManagedSession(for preview: ManagedPreview) throws -> ManagedScreenshotSession {
        let now = Date()
        try currentStore().validatePersonMemoryReview(preview.snapshot, for: person, at: now)
        guard let session = ManagedScreenshotSession.provisioned(at: now), session.matchesMemoryReviewAuthority(preview.session) else {
            throw ManagedScreenshotSession.Failure.invalidScope
        }
        return preview.session
    }

    private func managedReviewErrorMessage(_ error: Error) -> String {
        switch error {
        case ManagedScreenshotSession.Failure.invalidScope:
            "代管授權已失效，或記憶內容已變更。請重新核對後再送出。"
        case ManagedScreenshotSession.Failure.unavailable, ManagedScreenshotSession.Failure.httpStatus:
            "代管 AI 目前無法完成回顧。請稍後重試。"
        case PersonMemoryReviewInput.Failure.inputTooLarge, LocalPreferenceStore.StoreError.personMemoryReviewTooLarge:
            "這個範圍超過代管模型可完整處理的長度。可選擇單一分類或紀錄。"
        default:
            reviewErrorMessage(error)
        }
    }
    #endif

    private func showSource(_ selection: OpenedSource, from snapshot: PersonMemoryReviewSnapshot) {
        do {
            try currentStore().validatePersonMemoryReview(snapshot, for: person, at: Date())
            openedSource = openedSource == selection ? nil : selection
        } catch {
            review = nil
            openedSource = nil
            status = reviewErrorMessage(error)
        }
    }

    private func clear() {
        worker?.cancel()
        review = nil
        openedSource = nil
        #if DEBUG
        managedPreview = nil
        #endif
    }

    private func closeReview() {
        clear()
        dismiss()
    }

    private func reviewErrorMessage(_ error: Error) -> String {
        switch error {
        case PersonMemoryReviewModel.Failure.emptyEvidence, PersonMemoryReviewInput.Failure.emptyEvidence:
            "這個範圍沒有可用的已保存片段或已確認引文。"
        case PersonMemoryReviewModel.Failure.unavailable:
            "這台裝置目前無法使用 Apple Intelligence 進行本機回顧。"
        case PersonMemoryReviewModel.Failure.inputTooLarge, LocalPreferenceStore.StoreError.personMemoryReviewTooLarge:
            "這個範圍超過本機模型可完整處理的長度。可選擇單一分類或紀錄。"
        case PersonMemoryReviewModel.Failure.generationFailed:
            "本機模型目前無法完成回顧。"
        case LocalPreferenceStore.StoreError.stalePersonMemory, LocalPreferenceStore.StoreError.inactiveConsent:
            "記憶內容或授權已變更，請重新開啟回顧。"
        default:
            "這次回顧沒有得到可引用的結果。"
        }
    }
}

private extension PersonMemoryReviewOutput.Topic {
    var title: String {
        switch self {
        case .timing: "安排與時間"
        case .preference: "溝通偏好"
        case .boundary: "界線"
        }
    }
}

private struct MemoryImage: Transferable {
    let bytes: Data

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { image in
            MemoryImage(bytes: try read(image.file))
        }
    }

    static func read(_ url: URL) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let limit = ContextParser.maximumImportBytes
        guard let bytes = try file.read(upToCount: limit + 1), (1...limit).contains(bytes.count) else {
            throw ContextParserError.invalidFrame
        }
        return bytes
    }
}

extension LocalPerson {
    func label(in people: [LocalPerson]) -> String {
        if people.contains(where: { $0.id != id && $0.name.localizedStandardCompare(name) == .orderedSame }) {
            return "\(name) · \(id.uuidString.prefix(8))"
        }
        return name
    }
}

private extension MemoryObservation.Category {
    var title: String {
        switch self {
        case .plan: "約定與安排"
        case .preference: "明確表達的偏好"
        case .boundary: "明確表達的界線"
        case .other: "其他對話重點"
        case .copiedReply: "已複製的回覆"
        }
    }
}

extension PersonMemory.Source {
    var referenceTitle: String {
        switch self {
        case .text: "來源：對話文字"
        case .imageText, .confirmedScreenshot: "來源：對話截圖"
        case .copiedReply: "來源：已複製的回覆"
        }
    }

    fileprivate var title: String {
        switch self {
        case .text: "文字 · 模型整理待確認"
        case .imageText: "截圖文字 · 模型整理待確認"
        case .confirmedScreenshot: "已儲存截圖文字"
        case .copiedReply: "已複製"
        }
    }
}
