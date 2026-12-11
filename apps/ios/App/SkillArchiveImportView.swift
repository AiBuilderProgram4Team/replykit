#if DEBUG
import SwiftUI
import UniformTypeIdentifiers

struct SkillArchiveImportView: View {
    let client: SkillOperatorClient
    let onUseSkill: (SkillOperatorClient, SkillOperatorClient.ActivatedSkill) -> Void
    @Environment(InstalledSkillSession.self) private var installedSkillSession: InstalledSkillSession?

    @State private var phase = Phase.idle
    @State private var catalogPhase = CatalogPhase.idle
    @State private var activationPhase = ActivationPhase.idle
    @State private var marketplacePhase = MarketplacePhase.idle
    @State private var marketplaceQuery = ""
    @State private var marketplaceCapability: SkillOperatorClient.Capability?
    @State private var marketplaceReportTarget: MarketplaceReportTarget?
    @State private var isPickerPresented = false
    @State private var isConfirmationPresented = false
    @State private var isRollbackConfirmationPresented = false
    @State private var isRemovalConfirmationPresented = false
    @State private var isActivationConfirmationPresented = false
    @State private var operation: Task<Void, Never>?

    private enum Phase {
        case idle
        case selected(URL)
        case reviewing
        case reviewed(SkillOperatorClient.Review)
        case installing
        case installed(SkillOperatorClient.Pin)
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .reviewing, .installing: true
            default: false
            }
        }
    }

    private enum CatalogPhase {
        case idle
        case loading
        case loaded(SkillOperatorClient.Catalog, notice: CatalogNotice? = nil)
        case reviewing
        case reviewed(SkillOperatorClient.Catalog, SkillOperatorClient.RollbackReview)
        case rollingBack
        case restored(SkillOperatorClient.Pin)
        case reviewingRemoval(SkillOperatorClient.Catalog)
        case reviewedRemoval(SkillOperatorClient.Catalog, SkillOperatorClient.RemovalReview)
        case removing(SkillOperatorClient.Catalog)
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .loading, .reviewing, .rollingBack, .reviewingRemoval, .removing: true
            default: false
            }
        }
    }

    private enum CatalogNotice {
        case removed(SkillOperatorClient.Pin)
        case removalFailed(String)
    }

    private enum MarketplacePhase {
        case idle
        case loading
        case loaded([SkillOperatorClient.MarketplaceEntry])
        case failed

        var isLoading: Bool {
            if case .loading = self { return true }
            return false
        }
    }

    private struct MarketplaceReportTarget: Identifiable {
        let entry: SkillOperatorClient.MarketplaceEntry
        var id: SkillOperatorClient.Pin { entry.package.pin }
    }

    private enum ActivationPhase {
        case idle
        case reviewing
        case reviewed(SkillOperatorClient.ActivationReview)
        case activating
        case enabled(SkillOperatorClient.ActivatedSkill)
        case checking
        case deactivating(SkillOperatorClient.ActivatedSkill)
        case deactivated
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .reviewing, .activating, .checking, .deactivating: true
            default: false
            }
        }
    }

    private var isBusy: Bool { phase.isBusy || catalogPhase.isBusy || activationPhase.isBusy || marketplacePhase.isLoading }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            marketplaceSection
            Divider().padding(.vertical, 6)
            Text("匯入技能套件").font(.headline).accessibilityAddTraits(.isHeader)
            Button {
                phase = .idle
                isPickerPresented = true
            } label: {
                Label("從「檔案」選擇 ZIP", systemImage: "doc.badge.plus")
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(isBusy)
            .accessibilityIdentifier("skillArchiveChoose")

            switch phase {
            case .idle:
                EmptyView()
            case .selected(let file):
                detail("已選擇", file.lastPathComponent)
                if client.usesPrivatePairing {
                    Text("只會將這個 ZIP 傳送到已配對的 Mac，以審查技能。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Button(client.usesPrivatePairing ? "送交配對的 Mac 審查" : "送交本機審查") { review(file) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(isBusy)
                    .accessibilityIdentifier("skillArchiveReview")
            case .reviewing:
                ProgressView("正在審查技能套件")
            case .reviewed(let review):
                preview(review)
                Button("安裝已審查的版本") { isConfirmationPresented = true }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(isBusy)
                    .accessibilityIdentifier("skillArchiveInstall")
            case .installing:
                ProgressView("正在安裝技能套件")
            case .installed(let pin):
                Label("已安裝 \(pin.name) \(pin.version)", systemImage: "checkmark.circle")
                    .accessibilityIdentifier("skillArchiveInstalled")
                Text("套件保留在本機審查服務的測試工作階段。啟用須另外確認。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            case .failed(let message):
                Text(verbatim: message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("skillArchiveFailure")
            }

            Divider().padding(.vertical, 6)
            catalogSection
            activationSection
        }
        .fileImporter(isPresented: $isPickerPresented, allowedContentTypes: [.zip]) { result in
            switch result {
            case .success(let file): phase = .selected(file)
            case .failure: phase = .failed("無法開啟檔案，請重新選擇 ZIP。")
            }
        }
        .sheet(item: $marketplaceReportTarget) { target in
            MarketplaceReportSheet(client: client, entry: target.entry) {
                guard case .loaded(let entries) = marketplacePhase else { return }
                marketplacePhase = .loaded(entries.filter { $0.package.pin != target.id })
            }
        }
        .alert("確定安裝這個技能版本？", isPresented: $isConfirmationPresented) {
            Button("確認安裝") {
                guard case .reviewed(let reviewed) = phase else { return }
                install(reviewed)
            }
            .accessibilityIdentifier("skillArchiveConfirmInstall")
            Button("取消", role: .cancel) {}
        } message: {
            Text("此次確認只安裝套件。")
        }
        .onDisappear {
            operation?.cancel()
            operation = nil
            if phase.isBusy { phase = .idle }
            catalogPhase = .idle
            marketplacePhase = .idle
            if case .deactivating(let skill) = activationPhase {
                activationPhase = .enabled(skill)
            } else if activationPhase.isBusy {
                activationPhase = .idle
            }
            discardActivationReview()
        }
    }

    private var marketplaceSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("技能市集").font(.headline).accessibilityAddTraits(.isHeader)
            Text("瀏覽本機審查服務提供的技能，確認版本與權限後再安裝。")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            switch marketplacePhase {
            case .idle:
                marketplaceLoadButton("瀏覽技能市集")
            case .loading:
                ProgressView("正在載入技能市集")
            case .loaded(let entries):
                if entries.isEmpty {
                    Text("市集目前沒有提供技能。")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("skillMarketplaceEmpty")
                } else {
                    marketplaceList(entries)
                }
                marketplaceLoadButton("重新載入市集")
            case .failed:
                Text("無法讀取技能市集。請確認本機審查服務後再試。")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("skillMarketplaceFailure")
                marketplaceLoadButton("重試載入市集")
            }
        }
    }

    private func marketplaceLoadButton(_ title: LocalizedStringKey) -> some View {
        Button(title, systemImage: "square.grid.2x2", action: loadMarketplace)
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(isBusy)
            .accessibilityIdentifier("skillMarketplaceLoad")
    }

    private func marketplaceList(_ entries: [SkillOperatorClient.MarketplaceEntry]) -> some View {
        let query = marketplaceQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = entries.filter { entry in
            let package = entry.package
            if let marketplaceCapability, !package.capabilities.contains(marketplaceCapability) { return false }
            return query.isEmpty || [package.pin.name, package.pin.version, package.source].contains {
                $0.localizedStandardContains(query)
            }
        }
        return VStack(alignment: .leading, spacing: 10) {
            TextField("搜尋名稱、版本或來源", text: $marketplaceQuery)
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("skillMarketplaceSearch")
            Picker("用途", selection: $marketplaceCapability) {
                Text("全部用途").tag(nil as SkillOperatorClient.Capability?)
                ForEach([SkillOperatorClient.Capability.reply, .understand, .review], id: \.self) { capability in
                    Text(actionTitle(capability)).tag(Optional(capability))
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("skillMarketplaceCapability")

            if matches.isEmpty {
                Text("找不到符合條件的技能。")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("skillMarketplaceEmpty")
            }
            ForEach(matches, id: \.package.pin) { entry in
                marketplaceRow(entry)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("skillMarketplaceList")
    }

    private func marketplaceRow(_ entry: SkillOperatorClient.MarketplaceEntry) -> some View {
        let package = entry.package
        return VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: package.pin.name).font(.subheadline.weight(.semibold))
            detail("版本", package.pin.version)
            detail("來源", package.source)
            detail("授權條款", package.license)
            detail("權限需求", listing(package.permissions.map(allowedAccess)))
            detail("用途", listing(package.capabilities.map(actionTitle)))
            Button("審查此技能") { reviewMarketplace(entry) }
                .buttonStyle(.bordered)
                .disabled(isBusy)
                .accessibilityIdentifier("skillMarketplaceReview-\(package.pin.name)-\(package.pin.version)")
            Button("回報問題", systemImage: "flag") {
                marketplaceReportTarget = MarketplaceReportTarget(entry: entry)
            }
            .buttonStyle(.borderless)
            .disabled(isBusy)
            .accessibilityIdentifier("skillMarketplaceReport-\(package.pin.name)-\(package.pin.version)")
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }

    private func allowedAccess(_ permission: SkillOperatorClient.Permission) -> String {
        switch permission {
        case .selectedContext: String(localized: "已選取的對話")
        case .scopedMemory: String(localized: "指定對象的記憶")
        case .personalPreferences: String(localized: "個人偏好")
        case .scopedOutcomes: String(localized: "指定對象的互動結果")
        }
    }

    private var catalogSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("已安裝技能").font(.headline).accessibilityAddTraits(.isHeader)
            Button("查看已安裝技能", action: loadCatalog)
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(isBusy)
                .accessibilityIdentifier("skillCatalogLoad")

            switch catalogPhase {
            case .idle:
                EmptyView()
            case .loading:
                ProgressView("正在讀取已安裝技能")
            case .loaded(let catalog, let notice):
                if let notice { catalogNotice(notice) }
                catalogList(catalog, allowsManagement: true)
                if catalog.rollback != nil {
                    Button("查看可回復的版本") { reviewRollback(catalog) }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .disabled(isBusy)
                        .accessibilityIdentifier("skillRollbackReview")
                }
            case .reviewing:
                ProgressView("正在審查回復版本")
            case .reviewed(let catalog, let review):
                catalogList(catalog)
                rollbackPreview(review)
                Button("回復這個技能版本") { isRollbackConfirmationPresented = true }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(isBusy)
                    .accessibilityIdentifier("skillRollbackOpenConfirmation")
            case .rollingBack:
                ProgressView("正在回復技能版本")
            case .restored(let pin):
                Label("已回復 \(pin.name) \(pin.version)", systemImage: "checkmark.circle")
                    .accessibilityIdentifier("skillRollbackDone")
            case .reviewingRemoval(let catalog):
                ProgressView("正在審查解除安裝")
                catalogList(catalog)
            case .reviewedRemoval(let catalog, let review):
                catalogList(catalog)
                removalControls(review, catalog: catalog)
            case .removing(let catalog):
                ProgressView("正在解除安裝技能")
                catalogList(catalog)
            case .failed(let message):
                Text(verbatim: message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("skillCatalogFailure")
            }
        }
        .alert("確定回復技能版本？", isPresented: $isRollbackConfirmationPresented) {
            Button("確認回復") {
                guard case .reviewed(_, let review) = catalogPhase else { return }
                rollback(review)
            }
            .accessibilityIdentifier("skillRollbackConfirm")
            Button("取消", role: .cancel) {}
        } message: {
            if case .reviewed(_, let review) = catalogPhase {
                Text("將 \(review.current.pin.name) 從 \(review.current.pin.version) 回復至 \(review.previous.pin.version)。")
            }
        }
    }

    @ViewBuilder
    private func catalogNotice(_ notice: CatalogNotice) -> some View {
        switch notice {
        case .removed(let pin):
            Label("已解除安裝 \(pin.name) \(pin.version)", systemImage: "checkmark.circle")
                .accessibilityIdentifier("skillRemovalCompleted")
        case .removalFailed(let message):
            Text(verbatim: message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("skillRemovalFailure")
        }
    }

    private func catalogList(_ catalog: SkillOperatorClient.Catalog, allowsManagement: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if catalog.packages.isEmpty {
                Text("目前沒有已安裝的技能。").foregroundStyle(.secondary)
            }
            ForEach(catalog.packages, id: \.pin.name) { package in
                VStack(alignment: .leading, spacing: 4) {
                    Label("\(package.pin.name) \(package.pin.version)", systemImage: "shippingbox")
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("skillCatalogPackage-\(package.pin.name)")
                    if allowsManagement {
                        activationPicker(for: package, catalog: catalog)
                        Button("審查解除安裝") { reviewRemoval(package.pin, in: catalog) }
                            .buttonStyle(.bordered)
                            .disabled(isBusy)
                            .accessibilityLabel("審查解除安裝 \(package.pin.name) \(package.pin.version)")
                            .accessibilityIdentifier("skillRemovalReview-\(package.pin.name)")
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("skillCatalogList")
    }

    private func removalControls(_ review: SkillOperatorClient.RemovalReview,
                                 catalog: SkillOperatorClient.Catalog) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 12) {
                Text("審查解除安裝").font(.headline).accessibilityAddTraits(.isHeader)
                detail("技能", review.current.pin.name)
                detail("版本", review.current.pin.version)
                detail("套件摘要", review.current.pin.digest)
                Text("這次只會解除安裝此版本，並保留套件歷史。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("skillRemovalPreview")
            Button("解除安裝這個版本", role: .destructive) { isRemovalConfirmationPresented = true }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(isBusy)
                .accessibilityIdentifier("skillRemovalOpenConfirmation")
            Button("返回已安裝技能") { catalogPhase = .loaded(catalog) }
                .disabled(isBusy)
                .accessibilityIdentifier("skillRemovalDone")
        }
        .alert("確定解除安裝技能？", isPresented: $isRemovalConfirmationPresented) {
            Button("確認解除安裝", role: .destructive) { remove(review, from: catalog) }
                .accessibilityIdentifier("skillRemovalConfirm")
            Button("取消", role: .cancel) { catalogPhase = .loaded(catalog) }
                .accessibilityIdentifier("skillRemovalCancel")
        } message: {
            Text("解除安裝 \(review.current.pin.name) \(review.current.pin.version)。")
        }
    }

    @ViewBuilder
    private func activationPicker(for package: SkillOperatorClient.Package, catalog: SkillOperatorClient.Catalog) -> some View {
        if package.capabilities.count == 1, let action = package.capabilities.first {
            Button("審查啟用：\(actionTitle(action))") { reviewActivation(package.pin, action: action, in: catalog) }
                .buttonStyle(.bordered)
                .disabled(isBusy)
                .accessibilityIdentifier("skillActivationChoose-\(package.pin.name)")
        } else {
            Menu("審查啟用") {
                ForEach(package.capabilities, id: \.self) { action in
                    Button(actionTitle(action)) { reviewActivation(package.pin, action: action, in: catalog) }
                        .accessibilityIdentifier("skillActivationAction-\(action.rawValue)")
                }
            }
            .disabled(isBusy)
            .accessibilityIdentifier("skillActivationChoose-\(package.pin.name)")
        }
    }

    private var activationSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch activationPhase {
            case .idle:
                EmptyView()
            case .reviewing:
                ProgressView("正在審查技能啟用")
            case .reviewed(let review):
                activationPreview(review)
                Button("啟用已審查的動作") { isActivationConfirmationPresented = true }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(isBusy)
                    .accessibilityIdentifier("skillActivationOpenConfirmation")
            case .activating:
                ProgressView("正在啟用技能")
            case .enabled(let skill):
                activatedSkill(skill)
            case .checking:
                ProgressView("正在確認技能啟用狀態")
            case .deactivating:
                ProgressView("正在停用技能")
            case .deactivated:
                Label("已停用技能", systemImage: "checkmark.circle")
                    .accessibilityIdentifier("skillActivationStopped")
            case .failed(let message):
                Text(verbatim: message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("skillActivationFailure")
            }
        }
        .alert("確定啟用這個技能動作？", isPresented: $isActivationConfirmationPresented) {
            Button("確認啟用") {
                guard case .reviewed(let review) = activationPhase else { return }
                activate(review)
            }
            .accessibilityIdentifier("skillActivationConfirm")
            Button("取消", role: .cancel) {}
        } message: {
            if case .reviewed(let review) = activationPhase {
                Text("短暫啟用 \(review.package.pin.name) \(review.package.pin.version) 的「\(actionTitle(review.action))」。")
            }
        }
    }

    private func activationPreview(_ review: SkillOperatorClient.ActivationReview) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("審查技能啟用").font(.headline).accessibilityAddTraits(.isHeader)
            detail("技能", review.package.pin.name)
            detail("版本", review.package.pin.version)
            detail("套件摘要", review.package.pin.digest)
            detail("來源", review.package.source)
            detail("來源版本", review.package.sourceRevision)
            detail("授權條款", review.package.license)
            detail("啟用動作", actionTitle(review.action))
            detail("權限需求", listing(review.package.permissions.map(\.rawValue)))
            detail("脈絡需求", listing(review.package.contextRequirements.map(\.rawValue)))
            detail("技能指引", review.guidance)
        }
        .accessibilityIdentifier("skillActivationPreview")
    }

    private func activatedSkill(_ skill: SkillOperatorClient.ActivatedSkill) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            if let revocation = installedSkillSession?.revocation, revocation.skill == skill {
                if revocation.status == .withdrawn {
                    Label("此版本或其相依技能已下架", systemImage: "exclamationmark.circle")
                        .accessibilityIdentifier("skillActivationFailure")
                } else if revocation.status == .confirmed {
                    Label("已停用技能", systemImage: "checkmark.circle")
                        .accessibilityIdentifier("skillActivationStopped")
                } else if skill.isCurrent(at: context.date) {
                    Button("重試撤銷技能授權") { deactivate(skill) }
                        .buttonStyle(.bordered)
                        .disabled(isBusy)
                        .accessibilityIdentifier("skillActivationDeactivate")
                } else {
                    Text("這次啟用已到期。").foregroundStyle(.secondary)
                        .accessibilityIdentifier("skillActivationExpired")
                }
            } else if skill.isCurrent(at: context.date) {
                VStack(alignment: .leading, spacing: 8) {
                    Label("已啟用 \(skill.pin.name) \(skill.pin.version) · \(actionTitle(skill.action))",
                          systemImage: "bolt.badge.checkmark")
                        .accessibilityIdentifier("skillActivationLease")
                    Button("在助理使用") { checkActivation(skill, useInAssistant: true) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(isBusy)
                        .accessibilityIdentifier("skillActivationUse")
                    Button("確認啟用狀態") { checkActivation(skill, useInAssistant: false) }
                        .buttonStyle(.bordered)
                        .disabled(isBusy)
                        .accessibilityIdentifier("skillActivationStatus")
                    Button("停用技能") { deactivate(skill) }
                        .buttonStyle(.bordered)
                        .disabled(isBusy)
                        .accessibilityIdentifier("skillActivationDeactivate")
                }
            } else {
                Text("這次啟用已到期。").foregroundStyle(.secondary)
                    .accessibilityIdentifier("skillActivationExpired")
            }
        }
    }

    private func actionTitle(_ action: SkillOperatorClient.Capability) -> String {
        switch action {
        case .reply: String(localized: "擬回覆")
        case .understand: String(localized: "理解對話")
        case .review: String(localized: "檢查草稿")
        }
    }

    private func rollbackPreview(_ review: SkillOperatorClient.RollbackReview) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("審查回復內容").font(.headline).accessibilityAddTraits(.isHeader)
            detail("技能", review.current.pin.name)
            detail("目前版本", review.current.pin.version)
            detail("目前套件摘要", review.current.pin.digest)
            detail("回復至", review.previous.pin.version)
            detail("回復套件摘要", review.previous.pin.digest)
            detail("來源", review.previous.source)
            detail("來源版本", review.previous.sourceRevision)
            detail("授權條款", review.previous.license)
            detail("權限變更", describe(review.permissionChanges))
            detail("支援動作變更", describe(review.capabilityChanges))
            detail("依賴套件", listing(review.previous.dependencies.map { "\($0.name) \($0.version) (\($0.digest))" }))
        }
        .accessibilityIdentifier("skillRollbackPreview")
    }

    private func preview(_ review: SkillOperatorClient.Review) -> some View {
        let package = review.package
        return VStack(alignment: .leading, spacing: 12) {
            Text("審查技能資訊").font(.headline).accessibilityAddTraits(.isHeader)
            detail("技能", package.pin.name)
            detail("版本", package.pin.version)
            if let previousVersion = review.previousVersion {
                detail("已安裝版本", previousVersion)
            }
            detail("套件摘要", package.pin.digest)
            detail("來源", package.source)
            detail("來源版本", package.sourceRevision)
            detail("授權條款", package.license)
            detail("權限需求", listing(package.permissions.map(\.rawValue)))
            detail("脈絡需求", listing(package.contextRequirements.map(\.rawValue)))
            detail("支援動作", listing(package.capabilities.map(\.rawValue)))
            if let permissions = review.permissionChanges, let capabilities = review.capabilityChanges {
                detail("權限變更", describe(permissions))
                detail("支援動作變更", describe(capabilities))
            }
            detail("依賴套件", listing(package.dependencies.map { "\($0.name) \($0.version) (\($0.digest))" }))
            detail("技能指引", review.guidance)
        }
        .accessibilityIdentifier("skillArchivePreview")
    }

    private func describe(_ changes: SkillOperatorClient.Changes) -> String {
        if changes.added.isEmpty && changes.removed.isEmpty { return "無變更" }
        let added = changes.added.isEmpty ? "無" : changes.added.joined(separator: "、")
        let removed = changes.removed.isEmpty ? "無" : changes.removed.joined(separator: "、")
        return "新增：\(added)\n移除：\(removed)"
    }

    private func listing(_ values: [String]) -> String {
        values.isEmpty ? "無" : values.joined(separator: "\n")
    }

    private func detail(_ title: LocalizedStringKey, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.semibold))
            Text(verbatim: value)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private func failureMessage(_ error: Error, otherwise message: String) -> String {
        if case SkillOperatorClient.Failure.skillWithdrawn = error {
            return "此版本或其相依技能已下架。請重新載入市集。"
        }
        return message
    }

    private func review(_ file: URL) {
        discardActivationReview()
        catalogPhase = .idle
        phase = .reviewing
        operation = Task {
            let archive: Data
            do {
                archive = try await Task.detached { try SkillOperatorClient.readArchive(at: file) }.value
                try Task.checkCancellation()
            } catch {
                guard !Task.isCancelled else { return }
                phase = .failed("無法讀取 ZIP。請選擇大小不超過 132 KB 的本機檔案。")
                return
            }
            do {
                let receipt = try await client.review(archive)
                try Task.checkCancellation()
                phase = .reviewed(receipt)
            } catch {
                guard !Task.isCancelled else { return }
                phase = .failed(failureMessage(error, otherwise: "本機審查未通過。請確認套件格式與審查服務狀態，再選擇 ZIP。"))
            }
        }
    }

    private func loadMarketplace() {
        guard !isBusy else { return }
        marketplacePhase = .loading
        operation = Task {
            do {
                let entries = try await client.marketplace()
                try Task.checkCancellation()
                marketplacePhase = .loaded(entries)
            } catch {
                guard !Task.isCancelled else { return }
                marketplacePhase = .failed
            }
        }
    }

    private func reviewMarketplace(_ entry: SkillOperatorClient.MarketplaceEntry) {
        guard !isBusy else { return }
        let currentMarketplace = marketplacePhase
        discardActivationReview()
        catalogPhase = .idle
        marketplacePhase = .idle
        phase = .reviewing
        operation = Task {
            do {
                let receipt = try await client.reviewMarketplace(entry)
                try Task.checkCancellation()
                phase = .reviewed(receipt)
            } catch {
                guard !Task.isCancelled else { return }
                if case SkillOperatorClient.Failure.skillWithdrawn = error,
                   case .loaded(let entries) = currentMarketplace {
                    marketplacePhase = .loaded(entries.filter { $0.package.pin != entry.package.pin })
                }
                phase = .failed(failureMessage(error, otherwise: "無法審查市集技能。請重新載入市集後再試。"))
            }
        }
    }

    private func install(_ reviewed: SkillOperatorClient.Review) {
        installedSkillSession?.clearSelection(for: client)
        activationPhase = .idle
        catalogPhase = .idle
        phase = .installing
        operation = Task {
            do {
                _ = try await client.install(reviewed)
                try Task.checkCancellation()
                phase = .installed(reviewed.package.pin)
            } catch {
                guard !Task.isCancelled else { return }
                phase = .failed(failureMessage(error, otherwise: "無法確認安裝結果。請重新檢查審查服務與技能版本。"))
            }
        }
    }

    private func loadCatalog() {
        discardActivationReview()
        catalogPhase = .loading
        operation = Task {
            do {
                let catalog = try await client.installed()
                try Task.checkCancellation()
                if case .enabled(let skill) = activationPhase, !skill.isInstalled(in: catalog) {
                    activationPhase = .idle
                }
                catalogPhase = .loaded(catalog)
            } catch {
                guard !Task.isCancelled else { return }
                catalogPhase = .failed("無法讀取技能清單。請確認審查服務狀態後重試。")
            }
        }
    }

    private func reviewRollback(_ catalog: SkillOperatorClient.Catalog) {
        discardActivationReview()
        phase = .idle
        catalogPhase = .reviewing
        operation = Task {
            do {
                let review = try await client.reviewRollback(of: catalog)
                try Task.checkCancellation()
                catalogPhase = .reviewed(catalog, review)
            } catch {
                guard !Task.isCancelled else { return }
                catalogPhase = .failed(failureMessage(error, otherwise: "無法確認可回復的版本。請重新讀取技能清單。"))
            }
        }
    }

    private func rollback(_ review: SkillOperatorClient.RollbackReview) {
        installedSkillSession?.clearSelection(for: client)
        activationPhase = .idle
        catalogPhase = .rollingBack
        operation = Task {
            do {
                _ = try await client.rollback(review)
                try Task.checkCancellation()
                catalogPhase = .restored(review.previous.pin)
            } catch {
                guard !Task.isCancelled else { return }
                catalogPhase = .failed(failureMessage(error, otherwise: "無法確認回復結果。請重新讀取技能清單。"))
            }
        }
    }

    private func reviewRemoval(_ pin: SkillOperatorClient.Pin, in catalog: SkillOperatorClient.Catalog) {
        guard !isBusy else { return }
        discardActivationReview()
        phase = .idle
        catalogPhase = .reviewingRemoval(catalog)
        operation = Task {
            do {
                let review = try await client.reviewRemoval(of: pin, in: catalog)
                try Task.checkCancellation()
                catalogPhase = .reviewedRemoval(catalog, review)
            } catch {
                guard !Task.isCancelled else { return }
                catalogPhase = .loaded(catalog, notice: .removalFailed(removalMessage(error)))
            }
        }
    }

    private func remove(_ review: SkillOperatorClient.RemovalReview, from catalog: SkillOperatorClient.Catalog) {
        guard case .reviewedRemoval(_, let current) = catalogPhase, current.reviewID == review.reviewID,
              !isBusy else { return }
        catalogPhase = .removing(catalog)
        operation = Task {
            do {
                let remaining = try await client.remove(review)
                installedSkillSession?.clearSelection(for: client)
                activationPhase = .idle
                let updated = (try? await client.installed()) ?? remaining
                try Task.checkCancellation()
                catalogPhase = .loaded(updated, notice: .removed(review.current.pin))
            } catch {
                guard !Task.isCancelled else { return }
                catalogPhase = .loaded(catalog, notice: .removalFailed(removalMessage(error)))
            }
        }
    }

    private func removalMessage(_ error: Error) -> String {
        switch error {
        case SkillOperatorClient.Failure.removalUnavailable:
            "這個版本可能已變更，或仍被其他技能使用。請重新讀取清單，並先解除安裝依賴它的技能。"
        case SkillOperatorClient.Failure.removalReviewStale:
            "解除安裝審查已失效。請重新讀取清單後再審查。"
        case SkillOperatorClient.Failure.pairingUnavailable:
            "配對已失效。請重新配對後再試。"
        default:
            "無法確認解除安裝。請重新讀取技能清單。"
        }
    }

    private func discardActivationReview() {
        if case .reviewed = activationPhase { activationPhase = .idle }
    }

    private func reviewActivation(_ pin: SkillOperatorClient.Pin, action: SkillOperatorClient.Capability,
                                  in catalog: SkillOperatorClient.Catalog) {
        phase = .idle
        activationPhase = .reviewing
        operation = Task {
            do {
                let review = try await client.reviewActivation(of: pin, action: action, in: catalog)
                try Task.checkCancellation()
                activationPhase = .reviewed(review)
            } catch {
                guard !Task.isCancelled else { return }
                activationPhase = .failed(failureMessage(error, otherwise: "無法審查技能啟用。請重新讀取已安裝技能。"))
            }
        }
    }

    private func activate(_ review: SkillOperatorClient.ActivationReview) {
        installedSkillSession?.clearSelection(for: client)
        activationPhase = .activating
        operation = Task {
            do {
                let skill = try await client.activate(review)
                try Task.checkCancellation()
                activationPhase = .enabled(skill)
            } catch {
                guard !Task.isCancelled else { return }
                activationPhase = .failed(failureMessage(error, otherwise: "無法確認技能啟用。請重新讀取已安裝技能。"))
            }
        }
    }

    private func checkActivation(_ skill: SkillOperatorClient.ActivatedSkill, useInAssistant: Bool) {
        guard installedSkillSession?.revocation?.skill != skill else { return }
        activationPhase = .checking
        operation = Task {
            do {
                try await client.validateActivation(skill)
                try Task.checkCancellation()
                activationPhase = .enabled(skill)
                if useInAssistant { onUseSkill(client, skill) }
            } catch {
                guard !Task.isCancelled else { return }
                if case SkillOperatorClient.Failure.skillWithdrawn = error {
                    installedSkillSession?.confirmWithdrawal(skill)
                }
                activationPhase = .failed(failureMessage(error, otherwise: "無法確認技能的啟用狀態。請重新審查啟用。"))
            }
        }
    }

    private func deactivate(_ skill: SkillOperatorClient.ActivatedSkill) {
        installedSkillSession?.stop(skill)
        activationPhase = .deactivating(skill)
        operation = Task {
            do {
                try await client.deactivate(skill)
                try Task.checkCancellation()
                installedSkillSession?.confirmRevocation(skill)
                activationPhase = .deactivated
            } catch {
                guard !Task.isCancelled else { return }
                if case SkillOperatorClient.Failure.skillWithdrawn = error {
                    installedSkillSession?.confirmWithdrawal(skill)
                    activationPhase = .failed(failureMessage(error, otherwise: "無法確認停用結果。"))
                } else if installedSkillSession != nil {
                    activationPhase = .enabled(skill)
                } else {
                    activationPhase = .failed("無法確認停用結果。請檢查審查服務狀態。")
                }
            }
        }
    }
}

private struct MarketplaceReportSheet: View {
    let client: SkillOperatorClient
    let entry: SkillOperatorClient.MarketplaceEntry
    let onListingUnavailable: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var reason: SkillOperatorClient.MarketplaceReportReason?
    @State private var phase = Phase.selecting
    @State private var operation: Task<Void, Never>?

    private enum Phase: Equatable {
        case selecting
        case sending
        case received
        case failed(String, retryable: Bool)

        var canChooseReason: Bool {
            switch self {
            case .selecting, .failed(_, true): true
            default: false
            }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("技能版本") {
                    Text(verbatim: "\(entry.package.pin.name) \(entry.package.pin.version)")
                    Text("回報只包含技能版本、套件摘要與所選原因。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                statusSection

                if phase.canChooseReason || phase == .sending {
                    Section("問題類型") {
                        ForEach(SkillOperatorClient.MarketplaceReportReason.allCases, id: \.self) { choice in
                            Button {
                                reason = choice
                                phase = .selecting
                            } label: {
                                Label(title(choice), systemImage: reason == choice ? "checkmark.circle.fill" : "circle")
                            }
                            .accessibilityAddTraits(reason == choice ? .isSelected : [])
                            .accessibilityIdentifier("skillMarketplaceReportReason-\(choice.rawValue)")
                            .disabled(phase == .sending)
                        }
                    }
                }
            }
            .navigationTitle("回報技能問題")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if phase.canChooseReason || phase == .sending {
                        Button("取消", role: .cancel) { dismiss() }
                            .accessibilityIdentifier("skillMarketplaceReportCancel")
                            .disabled(phase == .sending)
                    } else {
                        Button("完成") { dismiss() }
                            .accessibilityIdentifier("skillMarketplaceReportDone")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if phase.canChooseReason || phase == .sending {
                        Button("送出回報", action: submit)
                            .accessibilityIdentifier("skillMarketplaceReportSubmit")
                            .disabled(reason == nil || phase == .sending)
                    }
                }
            }
        }
        .interactiveDismissDisabled(phase == .sending)
        .onDisappear { operation?.cancel() }
    }

    @ViewBuilder
    private var statusSection: some View {
        switch phase {
        case .selecting:
            EmptyView()
        case .sending:
            Section { ProgressView("正在送出回報") }
        case .received:
            Section {
                Label("已收到回報", systemImage: "checkmark.circle")
                    .accessibilityIdentifier("skillMarketplaceReportReceived")
            }
        case .failed(let message, _):
            Section {
                Label { Text(verbatim: message) } icon: { Image(systemName: "exclamationmark.circle") }
                    .accessibilityIdentifier("skillMarketplaceReportFailure")
            }
        }
    }

    private func submit() {
        guard phase.canChooseReason, let reason else { return }
        phase = .sending
        operation = Task {
            do {
                try await client.reportMarketplace(entry, reason: reason)
                try Task.checkCancellation()
                phase = .received
            } catch {
                guard !Task.isCancelled else { return }
                switch error {
                case SkillOperatorClient.Failure.skillWithdrawn:
                    onListingUnavailable()
                    phase = .failed("這個技能版本已下架。", retryable: false)
                case SkillOperatorClient.Failure.marketplaceEntryUnavailable:
                    onListingUnavailable()
                    phase = .failed("這個技能版本已變更。請重新載入市集。", retryable: false)
                case SkillOperatorClient.Failure.pairingUnavailable:
                    phase = .failed("配對已失效。請重新配對後再回報。", retryable: false)
                case SkillOperatorClient.Failure.marketplaceReportingUnavailable:
                    phase = .failed("本機審查服務目前無法接受回報。請稍後再試。", retryable: true)
                default:
                    phase = .failed("無法確認回報結果。請檢查連線後重試。", retryable: true)
                }
            }
        }
    }

    private func title(_ reason: SkillOperatorClient.MarketplaceReportReason) -> LocalizedStringKey {
        switch reason {
        case .security: "安全疑慮"
        case .privacy: "隱私疑慮"
        case .misleading: "資訊不實"
        case .other: "其他問題"
        }
    }
}
#endif
