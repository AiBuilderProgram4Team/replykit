import Foundation
import Security
import SwiftUI

#if DEBUG
struct ManagedOpenRouterModelsView: View {
    static let selectionKey = "replykitManagedMemoryModel"

    @AppStorage(ManagedOpenRouterModelsView.selectionKey) private var selectedModel = ""
    @Environment(\.scenePhase) private var scenePhase
    @State private var options: [ManagedScreenshotSession.ModelOption] = []
    @State private var refreshID = UUID()
    @State private var status = "正在確認模型清單"

    var body: some View {
        List {
            Section {
                Text("設定「對象」頁分析互動或擬回覆時使用的模型。這個設定不會分享對話。")
                    .foregroundStyle(.secondary)
                Text(status)
                    .accessibilityIdentifier("managedModelCatalogStatus")
                Button("重新整理模型清單", systemImage: "arrow.clockwise") { refreshID = UUID() }
            }
            if !options.isEmpty {
                Section("可選模型") {
                    ForEach(options) { option in
                        Button {
                            selectedModel = option.id
                            status = "目前選用 \(option.title)"
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(option.title)
                                    Text(option.id).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if selectedModel == option.id {
                                    Image(systemName: "checkmark")
                                        .accessibilityHidden(true)
                                }
                            }
                        }
                        .accessibilityAddTraits(selectedModel == option.id ? .isSelected : [])
                        .accessibilityIdentifier("managedModelOption-\(option.id)")
                    }
                }
            }
        }
        .navigationTitle("OpenRouter 模型")
        .task(id: refreshID) { await loadModels() }
        .onChange(of: scenePhase) { _, phase in
            options = []
            if phase == .active { refreshID = UUID() }
        }
    }

    private func loadModels() async {
        guard scenePhase == .active else { return }
        options = []
        status = "正在確認模型清單"
        do {
            let now = Date()
            if ManagedScreenshotSession.provisioned(at: now)?.authorization.memoryReview != true,
               ManagedScreenshotSession.supportsMemoryReviewRenewal(at: now) {
                try await ManagedScreenshotSession.renew()
            }
            guard let session = ManagedScreenshotSession.provisioned(at: Date()), session.authorization.memoryReview else {
                status = "這台裝置尚未開通對象頁的代管 OpenRouter。"
                return
            }
            let models = try await session.availableModels { @MainActor in
                guard scenePhase == .active,
                      let current = ManagedScreenshotSession.provisioned(at: Date()) else { return false }
                return current.matchesMemoryReviewAuthority(session)
            }
            try Task.checkCancellation()
            guard scenePhase == .active else { return }
            options = models
            if let selection = models.first(where: { $0.id == selectedModel }) {
                status = "目前選用 \(selection.title)"
            } else {
                status = models.isEmpty ? "服務目前沒有符合使用條件的模型。" : "請選擇要使用的模型。"
            }
        } catch {
            if !Task.isCancelled { status = "目前無法取得模型清單。請檢查代管連線後重試。" }
        }
    }
}
#endif

struct OpenRouterAuthorization: Codable, Equatable {
    fileprivate static let currentPolicyVersion = 1

    let key: String
    let revision: UUID
    fileprivate let policyVersion: Int
}

struct OpenRouterCredentialStore {
    enum Failure: Error {
        case invalidSetup
        case unavailable
        case cachedRepliesUnavailable
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.communication.spike.openrouter",
            kSecAttrAccount as String: "v1",
            kSecAttrSynchronizable as String: false
        ]
    }

    func authorization() throws -> OpenRouterAuthorization? {
        var request = query
        request[kSecReturnAttributes as String] = true
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        switch SecItemCopyMatching(request as CFDictionary, &result) {
        case errSecItemNotFound:
            return nil
        case errSecSuccess:
            guard let item = result as? [String: Any],
                  item[kSecAttrAccessible as String] as? String == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String,
                  let data = item[kSecValueData as String] as? Data, data.count <= 1_024,
                  let approval = try? JSONDecoder().decode(OpenRouterAuthorization.self, from: data),
                  approval.policyVersion == OpenRouterAuthorization.currentPolicyVersion,
                  OpenRouterReplyClient.validateKey(approval.key)
            else { throw Failure.unavailable }
            return approval
        default:
            throw Failure.unavailable
        }
    }

    func credential() throws -> String? { try authorization()?.key }

    func save(_ key: String, workspaceConfirmed: Bool, dedicatedKeyConfirmed: Bool) throws {
        guard workspaceConfirmed, dedicatedKeyConfirmed, OpenRouterReplyClient.validateKey(key) else {
            throw Failure.invalidSetup
        }
        do {
            try SnapshotStore.appGroupStore()?.clearModelReplies()
        } catch {
            throw Failure.cachedRepliesUnavailable
        }
        let approval = OpenRouterAuthorization(
            key: key, revision: UUID(), policyVersion: OpenRouterAuthorization.currentPolicyVersion
        )
        let attributes: [String: Any] = [
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: try JSONEncoder().encode(approval)
        ]
        switch SecItemUpdate(query as CFDictionary, attributes as CFDictionary) {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            let item = query.merging(attributes) { _, value in value }
            switch SecItemAdd(item as CFDictionary, nil) {
            case errSecSuccess:
                return
            case errSecDuplicateItem:
                guard SecItemUpdate(query as CFDictionary, attributes as CFDictionary) == errSecSuccess else {
                    throw Failure.unavailable
                }
            default:
                throw Failure.unavailable
            }
        default:
            throw Failure.unavailable
        }
    }

    func delete() throws {
        do {
            try SnapshotStore.appGroupStore()?.clearModelReplies()
        } catch {
            throw Failure.cachedRepliesUnavailable
        }
        switch SecItemDelete(query as CFDictionary) {
        case errSecSuccess, errSecItemNotFound:
            break
        default:
            throw Failure.unavailable
        }
    }
}

struct OpenRouterSettingsView: View {
    private enum KeyStatus {
        case empty, configured, unavailable

        var title: String {
            switch self {
            case .empty: "尚未設定金鑰"
            case .configured: "金鑰已儲存在此裝置"
            case .unavailable: "目前無法讀取金鑰"
            }
        }
    }

    private enum ConnectionStatus {
        case idle, checking(UUID), metadataAvailable, unavailable

        var requestID: UUID? {
            if case let .checking(id) = self { return id }
            return nil
        }

        var title: String {
            switch self {
            case .idle: "連線尚未檢查"
            case .checking: "正在檢查金鑰與路由資料"
            case .metadataAvailable: "金鑰與路由資料檢查通過"
            case .unavailable: "無法確認金鑰或路由資料，請檢查工作區設定。"
            }
        }
    }

    private let store = OpenRouterCredentialStore()
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var focusesKey: Bool
    @State private var key = ""
    @State private var workspaceConfirmed = false
    @State private var dedicatedKeyConfirmed = false
    @State private var status = KeyStatus.empty
    @State private var connection = ConnectionStatus.idle
    @State private var notice: String?
    @State private var confirmDeletion = false

    private var enteredKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Form {
            Section("OpenRouter · Azure") {
                Text(status.title)
                    .accessibilityIdentifier("openRouterCredentialStatus")
                Text("每次生成回覆前都會請你確認。獲准的片段會透過 OpenRouter 傳給 Azure 上的 GPT-5.4 Mini，並可能使用你的 OpenRouter 額度。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section("專用 API 金鑰") {
                SecureField("輸入 OpenRouter 金鑰", text: $key)
                    .focused($focusesKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit { focusesKey = false }
                    .privacySensitive()
                    .accessibilityIdentifier("openRouterAPIKey")
                Toggle("工作區僅允許 ZDR，已關閉記錄與資料廣播", isOn: $workspaceConfirmed)
                    .accessibilityIdentifier("openRouterNoPromptLogging")
                Toggle("專用金鑰已限額，工作區未連接自備 Azure", isOn: $dedicatedKeyConfirmed)
                    .accessibilityIdentifier("openRouterDedicatedKeyLimit")
                Button(status == .configured ? "更換金鑰" : "儲存金鑰", action: saveKey)
                    .accessibilityIdentifier("saveOpenRouterCredential")
                    .disabled(!workspaceConfirmed || !dedicatedKeyConfirmed || enteredKey.isEmpty)
            }
            if status == .configured {
                Section("連線") {
                    Text(connection.title)
                        .accessibilityIdentifier("openRouterConnectionStatus")
                    Text("檢查只讀取金鑰與路由資料。實際生成與資料保留需分開確認。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("檢查連線") { connection = .checking(UUID()) }
                        .accessibilityIdentifier("checkOpenRouterConnection")
                        .disabled(connection.requestID != nil)
                }
            }
            if status != .empty {
                Section {
                    Button("移除 OpenRouter 金鑰", role: .destructive) { confirmDeletion = true }
                        .accessibilityIdentifier("deleteOpenRouterCredential")
                }
            }
            if let notice {
                Section {
                    Text(notice)
                        .accessibilityIdentifier("openRouterCredentialNotice")
                }
            }
        }
        .navigationTitle("OpenRouter 設定")
        .confirmationDialog("移除 OpenRouter 金鑰？", isPresented: $confirmDeletion, titleVisibility: .visible) {
            Button("移除金鑰", role: .destructive, action: deleteKey)
                .accessibilityIdentifier("confirmDeleteOpenRouterCredential")
            Button("取消", role: .cancel) {}
        }
        .task(id: connection.requestID) { [requestID = connection.requestID] in
            guard let requestID else { return }
            await checkConnection(requestID)
        }
        .onAppear(perform: refreshStatus)
        .onDisappear {
            clearForm()
            connection = .idle
        }
        .onChange(of: scenePhase) {
            if scenePhase == .active {
                refreshStatus()
            } else {
                clearForm()
                connection = .idle
            }
        }
    }

    private func checkConnection(_ requestID: UUID) async {
        do {
            guard let approval = try store.authorization() else {
                connection = .unavailable
                return
            }
            try await OpenRouterReplyClient().checkConnection(key: approval.key)
            guard connection.requestID == requestID, !Task.isCancelled else { return }
            connection = (try store.authorization() == approval) ? .metadataAvailable : .idle
        } catch {
            guard connection.requestID == requestID, !Task.isCancelled else { return }
            connection = .unavailable
        }
    }

    private func saveKey() {
        do {
            try store.save(enteredKey, workspaceConfirmed: workspaceConfirmed, dedicatedKeyConfirmed: dedicatedKeyConfirmed)
            clearForm()
            connection = .idle
            notice = "金鑰已儲存在 Keychain。"
        } catch OpenRouterCredentialStore.Failure.invalidSetup {
            notice = "請檢查金鑰格式並完成設定確認。"
        } catch OpenRouterCredentialStore.Failure.cachedRepliesUnavailable {
            notice = "舊的暫存回覆清除失敗，請重試儲存。"
        } catch {
            notice = "無法儲存金鑰，請確認裝置已解鎖後重試。"
        }
        refreshStatus()
    }

    private func deleteKey() {
        do {
            try store.delete()
            clearForm()
            connection = .idle
            notice = "金鑰和暫存模型回覆已移除。"
        } catch OpenRouterCredentialStore.Failure.cachedRepliesUnavailable {
            notice = "暫存模型回覆清除失敗，請確認裝置已解鎖後重試。"
        } catch {
            notice = "無法移除金鑰，請確認裝置已解鎖後重試。"
        }
        refreshStatus()
    }

    private func refreshStatus() {
        do {
            status = try store.credential() == nil ? .empty : .configured
        } catch {
            status = .unavailable
        }
    }

    private func clearForm() {
        focusesKey = false
        key = ""
        workspaceConfirmed = false
        dedicatedKeyConfirmed = false
    }
}
