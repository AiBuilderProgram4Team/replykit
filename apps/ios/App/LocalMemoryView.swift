import SwiftUI

struct LocalMemoryView: View {
    private enum Field: Hashable {
        case conversation, value, evidence
    }

    @AppStorage("localMemoryOwner") private var ownerID = ""
    @AppStorage("localMemoryConversation") private var conversationID = ""
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var editingField: Field?
    @State private var requestedID = ""
    @State private var consent: PreferenceConsent?
    @State private var preferences: [LocalPreference] = []
    @State private var value = ""
    @State private var evidence = ""
    @State private var editingID: UUID?
    @State private var unavailable = false
    @State private var showingResetConfirmation = false
    @State private var resetFailed = false

    private var scope: PreferenceScope? {
        guard let owner = UUID(uuidString: ownerID), let conversation = UUID(uuidString: conversationID) else { return nil }
        return PreferenceScope(ownerID: owner, conversationID: conversation)
    }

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
                    if let consent {
                        LabeledContent("到期時間", value: consent.expiresAt.formatted())
                        Button("關閉並刪除這段對話的記憶", role: .destructive) {
                            change { store, consent in try store.revoke(consent) }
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
                    Text("你輸入的偏好會留在這部裝置，最多保存 7 天。")
                }
            }

            if consent != nil {
                Section(editingID == nil ? "新增偏好" : "編輯偏好") {
                    TextField("偏好，例如回覆簡短一點", text: $value)
                        .focused($editingField, equals: .value)
                        .accessibilityIdentifier("preferenceValue")
                    if editingID == nil {
                        TextField("為什麼要記住這項偏好？", text: $evidence)
                            .focused($editingField, equals: .evidence)
                            .accessibilityIdentifier("preferenceEvidence")
                    }
                    Button("儲存偏好", action: save)
                        .accessibilityIdentifier("savePreference")
                        .disabled(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                  (editingID == nil && evidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                    if editingID != nil { Button("取消編輯", action: clearEditor) }
                }

                if !preferences.isEmpty {
                    Section("已儲存的偏好") {
                        ForEach(preferences, id: \.id) { preference in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(preference.value).font(.headline)
                                Text(preference.evidenceNote)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .privacySensitive()
                            Button("編輯這項偏好") {
                                editingID = preference.id
                                value = preference.value
                            }
                            Button("刪除這項偏好及理由", role: .destructive) {
                                change { store, consent in try store.deleteEvidence(preference.evidenceID, for: consent) }
                                clearEditor()
                            }
                        }
                    }
                }
            }

            Section("裝置上的資料") {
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
            Text("這會清除所有本機對話的偏好及理由。")
        }
        .onChange(of: scenePhase, initial: true) {
            if scenePhase == .active {
                reload()
            } else {
                clearEditor()
                consent = nil
                preferences = []
            }
        }
        .task(id: consent?.expiresAt) {
            guard let expiry = consent?.expiresAt else { return }
            do { try await Task.sleep(for: .seconds(max(expiry.timeIntervalSinceNow, 0))) }
            catch { return }
            clearEditor()
            reload()
        }
    }

    private func select(_ id: UUID) {
        if ownerID.isEmpty { ownerID = UUID().uuidString }
        conversationID = id.uuidString
        requestedID = ""
        clearEditor()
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
        reload()
    }

    private func save() {
        change { store, consent in
            let now = Date()
            if let editingID {
                try store.correctPreference(editingID, value: value, for: consent, at: now)
            } else {
                _ = try store.savePreference(value, evidenceNote: evidence, for: consent, until: consent.expiresAt, at: now)
            }
        }
        if !unavailable { clearEditor() }
    }

    private func change(_ operation: (LocalPreferenceStore, PreferenceConsent) throws -> Void) {
        guard let consent else { return }
        do {
            guard let store = try LocalMemoryPersistence.open() else {
                reload()
                return
            }
            try operation(store, consent)
            reload()
        } catch {
            reload()
            unavailable = true
        }
    }

    private func reload() {
        consent = nil
        preferences = []
        unavailable = false
        guard let scope else { return }
        do {
            guard let store = try LocalMemoryPersistence.open() else { return }
            let now = Date()
            try store.purgeExpired(at: now)
            guard let current = try store.activeConsent(for: scope, at: now) else { return }
            preferences = try store.preferences(for: current, at: now)
            consent = current
        } catch {
            unavailable = true
        }
    }

    private func clearEditor() {
        editingField = nil
        editingID = nil
        value = ""
        evidence = ""
    }
}
