import SwiftUI
import UniformTypeIdentifiers

struct LocalMemoryView: View {
    static let selectedConversationKey = "localMemoryConversation"

    private enum Field: Hashable {
        case conversation, value, evidence, search, goalSearch, goalValue, goalEvidence
    }

    private enum Editor {
        case new
        case preference(UUID, expiresAt: Date)
        case evidence(LocalPreference)

        var title: String {
            switch self {
            case .new: "新增偏好"
            case .preference: "編輯偏好"
            case .evidence: "更正偏好依據"
            }
        }

        var requiresEvidence: Bool {
            if case .preference = self { return false }
            return true
        }

        var expiresAt: Date? {
            switch self {
            case .new: nil
            case let .preference(_, expiresAt): expiresAt
            case let .evidence(preference): preference.expiresAt
            }
        }
    }

    private struct EvidenceReplacement {
        let review: PreferenceEvidenceReview
        let value: String
        let note: String
    }

    private struct GoalSelection {
        let id: LocalCommunicationGoal.ID
        let evidenceID: UUID
        let expiresAt: Date
        let consent: PreferenceConsent
    }

    private struct PresentedGoal: Identifiable {
        let goal: LocalCommunicationGoal
        var matchField: LocalCommunicationGoalMatch.Field? = nil

        var id: LocalCommunicationGoal.ID { goal.id }
    }

    @AppStorage("localMemoryOwner") private var ownerID = ""
    @AppStorage(LocalMemoryView.selectedConversationKey) private var conversationID = ""
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var editingField: Field?
    @State private var requestedID = ""
    @State private var consent: PreferenceConsent?
    @State private var preferences: [LocalPreference] = []
    @State private var searchText = ""
    @State private var submittedQuery = ""
    @State private var value = ""
    @State private var evidence = ""
    @State private var editor: Editor = .new
    @State private var confirmingEvidenceReplacement = false
    @State private var evidenceReplacement: EvidenceReplacement?
    @State private var unavailable = false
    @State private var showingResetConfirmation = false
    @State private var resetFailed = false
    @State private var fileExport = MemoryFileExportState()
    @State private var confirmingForget = false
    @State private var forgetRequest: PreferenceEvidenceReview?
    @State private var preferenceVersionChanged = false
    @State private var goals: [PresentedGoal] = []
    @State private var conflicts: [LocalPreferenceConflict] = []
    @State private var nextConflict: LocalPreferenceConflict?
    @State private var firstConflictPreferenceID: UUID?
    @State private var secondConflictPreferenceID: UUID?
    @State private var conflictVersionChanged = false
    @State private var showingGoals = false
    @State private var goalSearchText = ""
    @State private var submittedGoalQuery = ""
    @State private var goalValue = ""
    @State private var goalEvidence = ""
    @State private var goalEditor: GoalSelection?
    @State private var removingGoal: GoalSelection?
    @State private var confirmingGoalRemoval = false
    @State private var goalVersionChanged = false

    private var scope: PreferenceScope? {
        guard let owner = UUID(uuidString: ownerID), let conversation = UUID(uuidString: conversationID) else { return nil }
        return PreferenceScope(ownerID: owner, conversationID: conversation)
    }

    private var selectedConsent: PreferenceConsent? {
        guard let consent, consent.scope == scope else { return nil }
        return consent
    }

    private var refreshDeadline: Date? {
        guard let consent = selectedConsent else { return nil }
        return [consent.expiresAt, preferences.map(\.expiresAt).min(), editor.expiresAt,
                goals.map(\.goal.expiresAt).min(), goalEditor?.expiresAt,
                conflicts.map(\.expiresAt).min()].compactMap { $0 }.min()
    }

    private var searchQuery: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var goalSearchQuery: String { goalSearchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Form {
            Section("選擇對話") {
                Button("新增本機對話") { select(UUID()) }
                    .accessibilityIdentifier("newLocalConversation")
                TextField("輸入現有對話代碼", text: $requestedID)
                    .focused($editingField, equals: .conversation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("requestedConversationID")
                Button("開啟本機對話") {
                    if let id = UUID(uuidString: requestedID) { select(id) }
                }
                .accessibilityIdentifier("openLocalConversation")
                .disabled(UUID(uuidString: requestedID) == nil)

                if scope != nil {
                    Text(conversationID).font(.caption.monospaced()).textSelection(.enabled)
                }
            }

            if scope != nil {
                Section {
                    if unavailable { Text("暫時無法讀取本機記憶，請再試一次。") }
                    if let consent = selectedConsent {
                        LabeledContent("到期時間", value: consent.expiresAt.formatted())
                        Button("關閉並刪除這段對話的記憶", role: .destructive) {
                            clearForget()
                            clearGoalActions()
                            clearExport()
                            clearSearches()
                            change { store, consent in try store.revoke(consent) }
                            LocalMemoryPersistence.refreshScreenshotPeople()
                            clearEditor()
                        }
                        .accessibilityIdentifier("revokeLocalMemory")
                    } else if !unavailable {
                        Text("這段對話的記憶已關閉。")
                            .accessibilityIdentifier("localMemoryDisabled")
                        Button("開啟本機記憶", action: enable)
                            .accessibilityIdentifier("enableLocalMemory")
                    }
                } header: {
                    Text("記憶設定")
                } footer: {
                    Text("你儲存的偏好與目標會留在這部裝置，最多保存 7 天。")
                }
            }

            if selectedConsent != nil {
                preferenceEditor
                preferenceSearch
                preferenceList
                conflictSection
                goalSection
            }

            Section("裝置上的資料") {
                if let selectedConsent {
                    Button("匯出這段對話的偏好") { requestExport(.preferences(selectedConsent)) }
                        .accessibilityIdentifier("exportLocalPreferences")
                        .disabled(fileExport.isBusy)
                    Button("匯出這段對話的溝通目標") { requestExport(.goals(selectedConsent)) }
                        .accessibilityIdentifier("exportLocalCommunicationGoals")
                        .disabled(fileExport.isBusy)
                }
                fileExport.statusView
                Button("刪除所有本機記憶", role: .destructive) { showingResetConfirmation = true }
                    .accessibilityIdentifier("resetLocalMemory")
                if resetFailed {
                    Text("未能刪除所有本機記憶，請再試一次。")
                        .accessibilityIdentifier("localMemoryResetFailed")
                }
            }
        }
        .navigationTitle("本機記憶")
        .navigationBarTitleDisplayMode(.inline)
        .alert("刪除所有本機記憶？", isPresented: $showingResetConfirmation) {
            Button("取消", role: .cancel) {}
            Button("刪除所有記憶", role: .destructive, action: reset)
        } message: {
            Text("這會清除所有本機對話的偏好、目標及其依據。")
        }
        .alert("更正這項偏好的依據？", isPresented: $confirmingEvidenceReplacement, presenting: evidenceReplacement) { request in
            Button("取消", role: .cancel, action: clearEvidenceReplacement)
            Button("更正依據並保留這項偏好", role: .destructive) { replaceEvidence(request) }
        } message: { request in
            Text("有 \(request.review.preferenceCount) 筆偏好使用舊依據。更正後，只保留本次確認的偏好，到期日不變。")
        }
        .alert("移除這項記憶？", isPresented: $confirmingForget, presenting: forgetRequest) { request in
            Button("取消", role: .cancel, action: clearForget)
                .accessibilityIdentifier("cancelLocalPreferenceForgetting")
            Button("只刪除此偏好", role: .destructive) { forget(request, removing: .preferenceOnly) }
                .accessibilityIdentifier("forgetOnlyLocalPreference")
            Button("移除依據及相關偏好", role: .destructive) { forget(request, removing: .evidenceAndDependents) }
                .accessibilityIdentifier("forgetLocalPreferenceEvidence")
        } message: { request in
            Text("有 \(request.preferenceCount) 筆偏好使用這項依據。移除依據時，這些偏好也會移除。")
        }
        .alert("移除這項溝通目標？", isPresented: $confirmingGoalRemoval, presenting: removingGoal) { request in
            Button("取消", role: .cancel) { removingGoal = nil }
            Button("移除目標與依據", role: .destructive) { removeGoal(request) }
                .accessibilityIdentifier("confirmLocalCommunicationGoalRemoval")
        } message: { _ in
            Text("這會移除目前對話的這項目標與它的依據。")
        }
        .modifier(MemoryFileExport(
            state: $fileExport,
            canConfirm: { selectedConsent == $0.consent },
            inScope: { scope == $0.consent.scope }
        ))
        .onDisappear {
            clearExport()
            clearForget()
            clearGoalActions()
            clearGoalSearch()
            clearConflicts()
            goals = []
        }
        .onChange(of: scope) {
            clearConflicts()
            clearExport()
            clearForget()
            clearGoalActions()
            clearEditor()
            clearSearches()
            reload()
        }
        .onAppear { if scenePhase == .active { reload() } }
        .onChange(of: scenePhase) {
            if scenePhase == .active {
                reload()
            } else {
                if scenePhase == .background { clearExport() }
                clearForget()
                clearGoalActions()
                clearEditor()
                clearSearches()
                clearConflicts()
                consent = nil
                preferences = []
                goals = []
            }
        }
        .task(id: refreshDeadline) {
            guard let expiry = refreshDeadline else { return }
            do { try await Task.sleep(for: .seconds(max(expiry.timeIntervalSinceNow, 0))) }
            catch { return }
            if let expiresAt = editor.expiresAt, expiresAt <= Date() { clearEditor() }
            if let expiresAt = goalEditor?.expiresAt, expiresAt <= Date() { clearGoalActions() }
            reload()
            if selectedConsent == nil {
                clearConflicts()
                clearExport()
                clearForget()
                clearGoalActions()
                clearEditor()
                clearSearches()
            }
        }
    }

    private var preferenceEditor: some View {
        Section(editor.title) {
            TextField("偏好，例如回覆簡短一點", text: $value)
                .focused($editingField, equals: .value)
                .accessibilityIdentifier("preferenceValue")
                .privacySensitive()
            if editor.requiresEvidence {
                TextField("記住這項偏好的依據", text: $evidence)
                    .focused($editingField, equals: .evidence)
                    .submitLabel(.done)
                    .onSubmit(requestSave)
                    .accessibilityIdentifier("preferenceEvidence")
                    .privacySensitive()
            }
            Button("儲存偏好", action: requestSave)
            .accessibilityIdentifier("savePreference")
            .disabled(!canSave)
            if editor.expiresAt != nil { Button("取消編輯", action: clearEditor) }
        }
    }

    private var canSave: Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        (!editor.requiresEvidence || !evidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private func requestSave() {
        guard canSave else { return }
        switch editor {
        case .new:
            change { store, consent in
                _ = try store.savePreference(value, evidenceNote: evidence, for: consent, until: consent.expiresAt, at: Date())
            }
        case let .preference(id, _):
            change { store, consent in
                try store.correctPreference(id, value: value, for: consent, at: Date())
            }
        case let .evidence(preference):
            clearEvidenceReplacement()
            editingField = nil
            change { store, consent in
                let review = try store.reviewPreferenceEvidence(preference, for: consent, at: Date())
                evidenceReplacement = EvidenceReplacement(review: review, value: value, note: evidence)
                confirmingEvidenceReplacement = true
            }
            return
        }
        if !unavailable { clearEditor() }
    }

    private var preferenceSearch: some View {
        Section {
            TextField("輸入關鍵字", text: $searchText)
                .focused($editingField, equals: .search)
                .submitLabel(.search)
                .onSubmit(search)
                .accessibilityIdentifier("localMemoryQuery")
                .privacySensitive()
            Button("搜尋目前對話", action: search)
                .accessibilityIdentifier("searchLocalMemory")
                .disabled(searchQuery.isEmpty || searchQuery.utf8.count > 8_192)
            if !submittedQuery.isEmpty {
                Button("清除搜尋") {
                    clearPreferenceSearch()
                    reload()
                }
                .accessibilityIdentifier("clearLocalMemorySearch")
            }
        } footer: {
            Text("搜尋只會查閱目前這段對話的本機偏好及其依據，最多顯示最近 20 筆結果。")
        }
    }

    @ViewBuilder
    private var preferenceList: some View {
        if !preferences.isEmpty || !submittedQuery.isEmpty || preferenceVersionChanged {
            Section(submittedQuery.isEmpty ? "已儲存的偏好" : "搜尋結果") {
                if preferenceVersionChanged {
                    Text("偏好或相關依據已變更，請重新選擇後再操作。")
                }
                if preferences.isEmpty && !unavailable {
                    Text("沒有符合的偏好。")
                        .accessibilityIdentifier("localMemoryNoMatches")
                }
                ForEach(preferences) { preference in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(preference.value).font(.headline)
                        Text(preference.evidenceNote).font(.subheadline)
                        LabeledContent("依據記錄於", value: preference.evidenceRecordedAt.formatted())
                        LabeledContent("偏好到期", value: preference.expiresAt.formatted())
                    }
                    .privacySensitive()
                    Button("編輯這項偏好") {
                        preferenceVersionChanged = false
                        editor = .preference(preference.id, expiresAt: preference.expiresAt)
                        value = preference.value
                        evidence = ""
                    }
                    Button("更正這項偏好的依據") {
                        preferenceVersionChanged = false
                        editor = .evidence(preference)
                        value = preference.value
                        evidence = preference.evidenceNote
                    }
                    .accessibilityIdentifier("editLocalMemoryEvidence")
                    Button("移除這項記憶…", role: .destructive) {
                        requestForget(preference)
                    }
                    .accessibilityIdentifier("forgetLocalPreference")
                }
            }
        }
    }

    @ViewBuilder
    private var conflictSection: some View {
        if preferences.count >= 2 || !conflicts.isEmpty || conflictVersionChanged {
            Section {
                if conflictVersionChanged {
                    Text("偏好或衝突標記已變更，請重新選擇。")
                }
                if preferences.count >= 2 {
                    conflictPicker("第一項偏好", selection: $firstConflictPreferenceID)
                        .accessibilityIdentifier("firstLocalPreferenceConflictChoice")
                    conflictPicker("第二項偏好", selection: $secondConflictPreferenceID)
                        .accessibilityIdentifier("secondLocalPreferenceConflictChoice")
                    Button("標註這兩項偏好互相衝突", action: recordConflict)
                        .accessibilityIdentifier("recordLocalPreferenceConflict")
                        .disabled(conflictChoices == nil)
                }
                ForEach(conflicts) { conflict in
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach([conflict.first, conflict.second]) { preference in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(preference.value).font(.headline)
                                Text(preference.evidenceNote).font(.subheadline)
                            }
                        }
                        Text("手動標註於 \(conflict.recordedAt.formatted())")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("localPreferenceConflictPair")
                    .privacySensitive()
                    Button("移除衝突標記", role: .destructive) {
                        conflictVersionChanged = false
                        change { store, consent in
                            try store.removePreferenceConflict(conflict, for: consent, at: Date())
                        }
                    }
                    .accessibilityIdentifier("removeLocalPreferenceConflict")
                }
                if nextConflict != nil {
                    Button("顯示更多", action: loadMoreConflicts)
                        .accessibilityIdentifier("loadMoreLocalPreferenceConflicts")
                }
            } header: {
                Text("偏好衝突")
            } footer: {
                Text("標記會保留兩項偏好與各自的依據。")
            }
        }
    }

    private func conflictPicker(_ label: String, selection: Binding<UUID?>) -> some View {
        Picker(label, selection: selection) {
            Text("請選擇").tag(nil as UUID?)
            ForEach(preferences) { preference in
                let note = preference.evidenceNote.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                Text("\(String(preference.value.prefix(48))) · \(String(note.prefix(48)))")
                    .tag(Optional(preference.id))
            }
        }
        .pickerStyle(.menu)
        .privacySensitive()
    }

    private var conflictChoices: (LocalPreference, LocalPreference)? {
        guard let first = preferences.first(where: { $0.id == firstConflictPreferenceID }),
              let second = preferences.first(where: { $0.id == secondConflictPreferenceID }),
              first.id != second.id else { return nil }
        return (first, second)
    }

    private func recordConflict() {
        guard let (first, second) = conflictChoices else { return }
        conflictVersionChanged = false
        change { store, consent in
            do {
                try store.recordPreferenceConflict(first, second, for: consent, at: Date())
            } catch LocalPreferenceStore.StoreError.stalePreference, LocalPreferenceStore.StoreError.missingPreference,
                    LocalPreferenceStore.StoreError.missingEvidence {
                throw LocalPreferenceStore.StoreError.staleConflict
            }
        }
        firstConflictPreferenceID = nil
        secondConflictPreferenceID = nil
    }

    private func clearConflicts() {
        conflicts = []
        nextConflict = nil
        firstConflictPreferenceID = nil
        secondConflictPreferenceID = nil
        conflictVersionChanged = false
    }

    private func loadMoreConflicts() {
        guard let consent = selectedConsent, let cursor = nextConflict else { return }
        do {
            guard let store = try LocalMemoryPersistence.open() else {
                reload()
                return
            }
            let page = try store.preferenceConflictPage(for: consent, at: Date(), after: cursor)
            var ids = Set(conflicts.map(\.id))
            conflicts += page.conflicts.filter { ids.insert($0.id).inserted }
            nextConflict = page.next
            conflictVersionChanged = false
        } catch LocalPreferenceStore.StoreError.staleConflict {
            reload()
            conflictVersionChanged = selectedConsent == consent
        } catch LocalPreferenceStore.StoreError.inactiveConsent {
            reload()
        } catch {
            reload()
            unavailable = true
        }
    }

    private var goalSection: some View {
        Section {
            Button {
                showingGoals.toggle()
                if !showingGoals {
                    clearGoalActions()
                    let wasSearching = !submittedGoalQuery.isEmpty
                    clearGoalSearch()
                    if wasSearching { reload() }
                }
            } label: {
                HStack {
                    Text("溝通目標")
                    Spacer()
                    Image(systemName: showingGoals ? "chevron.down" : "chevron.forward")
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .accessibilityValue(showingGoals ? "已展開" : "已收合")
            .accessibilityIdentifier("localCommunicationGoals")
            if showingGoals {
                goalSearchControls
                if goalVersionChanged { Text("這項目標已更新或移除，請重新選擇後再操作。") }
                if goals.isEmpty && !submittedGoalQuery.isEmpty && !unavailable {
                    Text("沒有符合的溝通目標。")
                        .accessibilityIdentifier("localCommunicationGoalNoMatches")
                }
                ForEach(goals) { entry in
                    let goal = entry.goal
                    VStack(alignment: .leading, spacing: 4) {
                        Text(goal.value).font(.headline)
                        Text(goal.evidenceNote).font(.subheadline)
                        if let field = entry.matchField {
                            Text(field == .goal ? "符合目標內容" : "符合目標依據")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("localCommunicationGoalMatchField")
                        }
                        LabeledContent("由你確認於", value: goal.evidenceRecordedAt.formatted())
                        LabeledContent("到期時間", value: goal.expiresAt.formatted())
                    }
                    .privacySensitive()
                    Button("編輯這項目標") { editGoal(goal) }
                        .accessibilityIdentifier("editLocalCommunicationGoal")
                    Button("移除這項目標…", role: .destructive) {
                        guard let selection = selectGoal(goal) else { return }
                        editingField = nil
                        removingGoal = selection
                        confirmingGoalRemoval = true
                    }
                    .accessibilityIdentifier("removeLocalCommunicationGoal")
                }
                TextField("目標，例如讓對方知道我的界線", text: $goalValue)
                    .focused($editingField, equals: .goalValue)
                    .accessibilityIdentifier("localCommunicationGoalValue")
                    .privacySensitive()
                TextField("你設定這項目標的原因", text: $goalEvidence)
                    .focused($editingField, equals: .goalEvidence)
                    .accessibilityIdentifier("localCommunicationGoalEvidence")
                    .privacySensitive()
                if let expiresAt = goalEditor?.expiresAt ?? selectedConsent?.expiresAt {
                    LabeledContent("目標到期", value: expiresAt.formatted())
                }
                Button(goalEditor == nil ? "儲存目標到這段對話" : "更新這段對話的目標", action: saveGoal)
                    .accessibilityIdentifier("saveLocalCommunicationGoal")
                    .disabled(!canSaveGoal)
                if goalEditor != nil { Button("取消編輯目標", action: clearGoalActions) }
            }
        }
    }

    @ViewBuilder
    private var goalSearchControls: some View {
        TextField("輸入目標或依據關鍵字", text: $goalSearchText)
            .focused($editingField, equals: .goalSearch)
            .submitLabel(.search)
            .onSubmit(searchGoals)
            .accessibilityIdentifier("localCommunicationGoalQuery")
            .privacySensitive()
        Button("搜尋目前對話的目標", action: searchGoals)
            .accessibilityIdentifier("searchLocalCommunicationGoals")
            .disabled(goalSearchQuery.isEmpty || goalSearchQuery.utf8.count > 8_192)
        if !submittedGoalQuery.isEmpty {
            Button("清除目標搜尋") {
                clearGoalSearch()
                reload()
            }
            .accessibilityIdentifier("clearLocalCommunicationGoalSearch")
        }
    }

    private var canSaveGoal: Bool {
        !goalValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !goalEvidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func selectGoal(_ goal: LocalCommunicationGoal) -> GoalSelection? {
        guard let consent = selectedConsent, goal.scope == consent.scope, Date() < goal.expiresAt else { return nil }
        return GoalSelection(id: goal.id, evidenceID: goal.evidenceID, expiresAt: goal.expiresAt, consent: consent)
    }

    private func editGoal(_ goal: LocalCommunicationGoal) {
        guard let selection = selectGoal(goal) else { return }
        goalVersionChanged = false
        goalEditor = selection
        goalValue = goal.value
        goalEvidence = goal.evidenceNote
    }

    private func saveGoal() {
        guard canSaveGoal else { return }
        if let goalEditor, goalEditor.consent != selectedConsent || goalEditor.expiresAt <= Date() {
            clearGoalActions()
            return
        }
        goalVersionChanged = false
        change { store, consent in
            let now = Date()
            if let goalEditor {
                try store.correctCommunicationGoal(goalEditor.id, expectedEvidenceID: goalEditor.evidenceID,
                                                   value: goalValue, evidenceNote: goalEvidence,
                                                   for: consent, at: now)
            } else {
                _ = try store.saveCommunicationGoal(goalValue, evidenceNote: goalEvidence, for: consent,
                                                    until: consent.expiresAt, at: now)
            }
        }
        if !unavailable && !goalVersionChanged { clearGoalActions() }
    }

    private func removeGoal(_ selection: GoalSelection) {
        clearGoalActions()
        guard selection.consent == selectedConsent, Date() < selection.expiresAt else { return }
        change { store, consent in
            try store.deleteCommunicationGoal(selection.id, expectedEvidenceID: selection.evidenceID, for: consent, at: Date())
        }
    }

    private func clearGoalActions() {
        if editingField == .goalValue || editingField == .goalEvidence { editingField = nil }
        goalValue = ""
        goalEvidence = ""
        goalEditor = nil
        removingGoal = nil
        confirmingGoalRemoval = false
        goalVersionChanged = false
    }

    private func select(_ id: UUID) {
        if ownerID.isEmpty { ownerID = UUID().uuidString }
        conversationID = id.uuidString
        requestedID = ""
        clearEditor()
        clearGoalActions()
        clearSearches()
        reload()
    }

    private func enable() {
        guard let scope else { return }
        do {
            let store = try LocalMemoryPersistence.open(creating: true)
            let now = Date()
            _ = try store?.optIn(for: scope, until: now.addingTimeInterval(7 * 86_400), at: now)
            reload()
        } catch {
            unavailable = true
        }
    }

    private func reset() {
        clearExport()
        clearForget()
        clearGoalActions()
        do {
            try LocalMemoryPersistence.reset()
        } catch {
            resetFailed = true
            reload()
            return
        }
        resetFailed = false
        conversationID = ""
        requestedID = ""
        clearEditor()
        clearSearches()
        reload()
    }

    private func replaceEvidence(_ request: EvidenceReplacement) {
        clearEvidenceReplacement()
        change { store, consent in
            _ = try store.replaceEvidenceForPreference(
                request.review, value: request.value, note: request.note, for: consent, at: Date()
            )
        }
        if !unavailable { clearEditor() }
    }

    private func search() {
        let query = searchQuery
        guard selectedConsent != nil, !query.isEmpty, query.utf8.count <= 8_192 else { return }
        editingField = nil
        submittedQuery = query
        reload()
    }

    private func searchGoals() {
        let query = goalSearchQuery
        guard selectedConsent != nil, !query.isEmpty, query.utf8.count <= 8_192 else { return }
        editingField = nil
        submittedGoalQuery = query
        reload()
    }

    private func change(_ operation: (LocalPreferenceStore, PreferenceConsent) throws -> Void) {
        guard let consent = selectedConsent else { return }
        clearExport()
        do {
            guard let store = try LocalMemoryPersistence.open() else {
                reload()
                return
            }
            try operation(store, consent)
            reload()
        } catch LocalPreferenceStore.StoreError.staleGoal, LocalPreferenceStore.StoreError.missingGoal {
            reload()
            clearGoalActions()
            goalVersionChanged = true
        } catch LocalPreferenceStore.StoreError.staleConflict {
            reload()
            conflictVersionChanged = true
        } catch LocalPreferenceStore.StoreError.stalePreference, LocalPreferenceStore.StoreError.missingPreference,
                LocalPreferenceStore.StoreError.missingEvidence {
            reload()
            clearEditor()
            clearForget()
            preferenceVersionChanged = true
        } catch {
            reload()
            unavailable = true
        }
    }

    private func reload() {
        let previousConsent = selectedConsent
        consent = nil
        preferences = []
        goals = []
        conflicts = []
        nextConflict = nil
        firstConflictPreferenceID = nil
        secondConflictPreferenceID = nil
        unavailable = false
        defer { if selectedConsent == nil { clearGoalSearch() } }
        guard let scope else { return }
        do {
            guard let store = try LocalMemoryPersistence.open() else { return }
            let now = Date()
            try store.purgeExpired(at: now)
            guard let current = try store.activeConsent(for: scope, at: now) else { return }
            if current != previousConsent {
                clearGoalSearch()
                clearConflicts()
            }
            consent = current
            let firstPage = try store.preferenceConflictPage(for: current, at: now)
            conflicts = firstPage.conflicts
            nextConflict = firstPage.next
            if submittedQuery.isEmpty {
                preferences = try store.preferences(for: current, at: now)
            } else {
                preferences = try store.retrievePreferences(matching: submittedQuery, for: current, at: now)
                    .map(\.preference)
            }
            if submittedGoalQuery.isEmpty {
                goals = try store.communicationGoals(for: current, at: now).map { PresentedGoal(goal: $0) }
            } else {
                goals = try store.retrieveCommunicationGoals(matching: submittedGoalQuery, for: current, at: now)
                    .map { PresentedGoal(goal: $0.goal, matchField: $0.field) }
            }
        } catch {
            unavailable = true
        }
    }

    private func clearEditor() {
        editingField = nil
        editor = .new
        value = ""
        evidence = ""
        clearEvidenceReplacement()
    }

    private func clearEvidenceReplacement() {
        confirmingEvidenceReplacement = false
        evidenceReplacement = nil
    }

    private func clearSearches() {
        clearPreferenceSearch()
        clearGoalSearch()
    }

    private func clearPreferenceSearch() {
        searchText = ""
        submittedQuery = ""
    }

    private func clearGoalSearch() {
        if editingField == .goalSearch { editingField = nil }
        goalSearchText = ""
        submittedGoalQuery = ""
    }

    private func requestForget(_ preference: LocalPreference) {
        clearForget()
        editingField = nil
        change { store, consent in
            forgetRequest = try store.reviewPreferenceEvidence(preference, for: consent, at: Date())
            confirmingForget = true
        }
    }

    private func forget(_ request: PreferenceEvidenceReview, removing removal: PreferenceEvidenceReview.Removal) {
        clearForget()
        change { store, consent in
            try store.forget(request, removing: removal, for: consent, at: Date())
        }
        clearEditor()
    }

    private func clearForget() {
        confirmingForget = false
        forgetRequest = nil
        preferenceVersionChanged = false
    }

    private func requestExport(_ contents: MemoryFileExportState.Contents) {
        guard scenePhase == .active else { return }
        fileExport.prepare(contents)
    }

    private func clearExport() {
        fileExport.clear()
    }
}

struct MemoryFileExportState {
    enum Contents: Sendable {
        case preferences(PreferenceConsent)
        case goals(PreferenceConsent)
        case person(LocalPerson, PreferenceConsent, displayName: String)

        var consent: PreferenceConsent {
            switch self {
            case .preferences(let consent), .goals(let consent), .person(_, let consent, _): consent
            }
        }

        var label: String {
            switch self {
            case .preferences: "偏好"
            case .goals: "溝通目標"
            case .person: "對話紀錄"
            }
        }

        var title: String {
            switch self {
            case .preferences, .goals: "匯出這段對話的\(label)？"
            case .person(_, _, let displayName): "匯出 \(displayName) 的對話紀錄？"
            }
        }

        var disclosure: String {
            switch self {
            case .preferences, .goals:
                "JSON 會包含這段對話的\(label)及其依據。檔案不會加密或隨本機記憶刪除。若選擇雲端資料夾，檔案可能依該服務的設定同步。"
            case .person:
                "JSON 會包含這位對象所有仍可存取的紀錄，包括原始片段、已複製的回覆及待確認的整理內容。畫面的搜尋和篩選只影響顯示。檔案內的對話及引用可直接讀取，須另行刪除。若選擇雲端資料夾，檔案可能依服務設定同步。"
            }
        }

        var accessibilityPrefix: String {
            switch self {
            case .preferences: "localPreferenceExport"
            case .goals: "localCommunicationGoalExport"
            case .person: "personMemoryExport"
            }
        }

        var filePrefix: String {
            switch self {
            case .preferences: "ReplyKit-Preferences"
            case .goals: "ReplyKit-Communication-Goals"
            case .person: "ReplyKit-Person-Memory"
            }
        }
    }

    fileprivate struct Request: Identifiable {
        let id = UUID()
        let contents: Contents
    }

    fileprivate enum Outcome {
        case succeeded
        case failed
        case tooLarge

        var isSuccess: Bool { self == .succeeded }
    }

    fileprivate struct Status {
        let contents: Contents
        let outcome: Outcome
    }

    fileprivate var pendingConfirmation: Request?
    fileprivate var isConfirming = false
    fileprivate var request: Request?
    fileprivate var write: Task<Void, Never>?
    fileprivate var status: Status?
    var isBusy: Bool { request != nil }

    @ViewBuilder var statusView: some View {
        if let status {
            let message = switch status.outcome {
            case .succeeded: "已將\(status.contents.label)匯出為 JSON。"
            case .tooLarge: "紀錄超過匯出上限，沒有寫入檔案。"
            case .failed: "無法匯出。請確認記憶授權有效，並選擇可寫入的資料夾。"
            }
            Text(message).accessibilityIdentifier(status.contents.accessibilityPrefix + (status.outcome.isSuccess ? "Complete" : "Failed"))
        }
    }

    mutating func prepare(_ contents: Contents) {
        guard !isBusy else { return }
        status = nil
        pendingConfirmation = Request(contents: contents)
        isConfirming = true
    }

    mutating func clear() {
        isConfirming = false
        pendingConfirmation = nil
        request = nil
        write?.cancel()
        write = nil
        status = nil
    }
}

struct MemoryFileExport: ViewModifier {
    @Binding var state: MemoryFileExportState
    let canConfirm: (MemoryFileExportState.Contents) -> Bool
    let inScope: (MemoryFileExportState.Contents) -> Bool
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .alert(state.pendingConfirmation?.contents.title ?? "匯出記憶？",
                   isPresented: $state.isConfirming, presenting: state.pendingConfirmation) { request in
                Button("取消", role: .cancel) { state.clear() }
                Button("選擇儲存資料夾") { chooseFolder(for: request) }
            } message: { request in
                Text(request.contents.disclosure)
            }
            .background {
                if let request = state.request, state.write == nil {
                    FolderPicker(request: request, receive: receiveFolder)
                        .id(request.id)
                }
            }
    }

    private func chooseFolder(for request: MemoryFileExportState.Request) {
        guard state.pendingConfirmation?.id == request.id else { return }
        guard canConfirm(request.contents), scenePhase == .active else {
            state.clear()
            return
        }
        state.pendingConfirmation = nil
        state.request = request
    }

    private func receiveFolder(_ request: MemoryFileExportState.Request, result: Result<[URL], any Error>) {
        guard state.request?.id == request.id, state.write == nil else { return }
        guard inScope(request.contents), scenePhase != .background else {
            state.clear()
            return
        }
        guard case let .success(urls) = result, urls.count == 1 else {
            state.clear()
            if case let .failure(error) = result, (error as? CocoaError)?.code != .userCancelled {
                state.status = .init(contents: request.contents, outcome: .failed)
            }
            return
        }
        let folder = urls[0]
        let contents = request.contents
        state.write = Task {
            let write = Task.detached(priority: .userInitiated) {
                try Self.write(contents, to: folder)
            }
            let result = await withTaskCancellationHandler { await write.result } onCancel: { write.cancel() }
            guard state.request?.id == request.id else { return }
            state.clear()
            let outcome: MemoryFileExportState.Outcome = switch result {
            case .success: .succeeded
            case .failure(let error) where (error as? LocalPreferenceStore.StoreError) == .exportTooLarge: .tooLarge
            case .failure: .failed
            }
            state.status = .init(contents: contents, outcome: outcome)
        }
    }

    private nonisolated static func write(_ contents: MemoryFileExportState.Contents, to folder: URL) throws {
        try Task.checkCancellation()
        guard folder.isFileURL, folder.startAccessingSecurityScopedResource() else {
            throw CocoaError(.fileWriteNoPermission)
        }
        defer { folder.stopAccessingSecurityScopedResource() }

        var coordinationError: NSError?
        var writeResult: Result<Void, any Error>?
        NSFileCoordinator().coordinate(writingItemAt: folder, options: .forMerging, error: &coordinationError) { folder in
            writeResult = Result {
                try Task.checkCancellation()
                guard let store = try LocalMemoryPersistence.open() else {
                    throw LocalPreferenceStore.StoreError.inactiveConsent
                }
                let name = "\(contents.filePrefix)-\(UUID().uuidString).json"
                let destination = folder.appending(path: name, directoryHint: .notDirectory)
                let publish: (Data) throws -> Void = { data in
                    try Self.withStagedFile(in: folder, destination: destination) { write, deliver in
                        try write(data)
                        try deliver()
                    }
                }
                switch contents {
                case .preferences(let consent):
                    try store.withPreferenceExport(for: consent, clock: { Date() }, publish: publish)
                case .goals(let consent):
                    try store.withCommunicationGoalExport(for: consent, clock: { Date() }, publish: publish)
                case .person(let person, let consent, _):
                    try store.withPersonMemoryExport(for: person, consent: consent, clock: { Date() }, publish: publish)
                }
            }
        }
        if let coordinationError { throw coordinationError }
        guard let writeResult else { throw CocoaError(.fileWriteUnknown) }
        try writeResult.get()
    }

    private nonisolated static func withStagedFile(
        in folder: URL, destination: URL,
        run: ((Data) throws -> Void, () throws -> Void) throws -> Void
    ) throws {
        let manager = FileManager.default
        let directory = folder.appending(path: ".replykit-export-\(UUID().uuidString)", directoryHint: .isDirectory)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: directory) }
        let staged = directory.appending(path: "data", directoryHint: .notDirectory)
        try run({ data in
            try Task.checkCancellation()
            try data.write(to: staged, options: [.withoutOverwriting, .completeFileProtection])
        }, {
            try Task.checkCancellation()
            try manager.moveItem(at: staged, to: destination)
        })
    }

    private struct FolderPicker: View {
        let request: MemoryFileExportState.Request
        let receive: (MemoryFileExportState.Request, Result<[URL], any Error>) -> Void
        @State private var isPresented = false

        var body: some View {
            Color.clear
                .allowsHitTesting(false)
                .task { isPresented = true }
                .fileImporter(isPresented: $isPresented, allowedContentTypes: [.folder], allowsMultipleSelection: false) {
                    receive(request, $0)
                } onCancellation: {
                    receive(request, .failure(CocoaError(.userCancelled)))
                }
        }
    }
}
