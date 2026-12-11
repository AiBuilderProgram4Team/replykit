#if DEBUG
import SwiftUI
import UniformTypeIdentifiers

struct SkillArchiveImportView: View {
    let client: SkillOperatorClient

    @State private var phase = Phase.idle
    @State private var catalogPhase = CatalogPhase.idle
    @State private var isPickerPresented = false
    @State private var isConfirmationPresented = false
    @State private var isRollbackConfirmationPresented = false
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
        case loaded(SkillOperatorClient.Catalog)
        case reviewing
        case reviewed(SkillOperatorClient.Catalog, SkillOperatorClient.RollbackReview)
        case rollingBack
        case restored(SkillOperatorClient.Pin)
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .loading, .reviewing, .rollingBack: true
            default: false
            }
        }
    }

    private var isBusy: Bool { phase.isBusy || catalogPhase.isBusy }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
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
        }
        .fileImporter(isPresented: $isPickerPresented, allowedContentTypes: [.zip]) { result in
            switch result {
            case .success(let file): phase = .selected(file)
            case .failure: phase = .failed("無法開啟檔案，請重新選擇 ZIP。")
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
            case .loaded(let catalog):
                catalogList(catalog)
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

    private func catalogList(_ catalog: SkillOperatorClient.Catalog) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if catalog.packages.isEmpty {
                Text("目前沒有已安裝的技能。").foregroundStyle(.secondary)
            }
            ForEach(catalog.packages, id: \.pin.name) { package in
                Label("\(package.pin.name) \(package.pin.version)", systemImage: "shippingbox")
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("skillCatalogPackage-\(package.pin.name)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("skillCatalogList")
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

    private func review(_ file: URL) {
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
                phase = .failed("本機審查未通過。請確認套件格式與審查服務狀態，再選擇 ZIP。")
            }
        }
    }

    private func install(_ reviewed: SkillOperatorClient.Review) {
        catalogPhase = .idle
        phase = .installing
        operation = Task {
            do {
                _ = try await client.install(reviewed)
                try Task.checkCancellation()
                phase = .installed(reviewed.package.pin)
            } catch {
                guard !Task.isCancelled else { return }
                phase = .failed("無法確認安裝結果。請重新檢查審查服務與技能版本。")
            }
        }
    }

    private func loadCatalog() {
        catalogPhase = .loading
        operation = Task {
            do {
                let catalog = try await client.installed()
                try Task.checkCancellation()
                catalogPhase = .loaded(catalog)
            } catch {
                guard !Task.isCancelled else { return }
                catalogPhase = .failed("無法讀取技能清單。請確認審查服務狀態後重試。")
            }
        }
    }

    private func reviewRollback(_ catalog: SkillOperatorClient.Catalog) {
        phase = .idle
        catalogPhase = .reviewing
        operation = Task {
            do {
                let review = try await client.reviewRollback(of: catalog)
                try Task.checkCancellation()
                catalogPhase = .reviewed(catalog, review)
            } catch {
                guard !Task.isCancelled else { return }
                catalogPhase = .failed("無法確認可回復的版本。請重新讀取技能清單。")
            }
        }
    }

    private func rollback(_ review: SkillOperatorClient.RollbackReview) {
        catalogPhase = .rollingBack
        operation = Task {
            do {
                _ = try await client.rollback(review)
                try Task.checkCancellation()
                catalogPhase = .restored(review.previous.pin)
            } catch {
                guard !Task.isCancelled else { return }
                catalogPhase = .failed("無法確認回復結果。請重新讀取技能清單。")
            }
        }
    }
}
#endif
