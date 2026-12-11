#if DEBUG
import Observation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
@Observable
final class InstalledSkillSession {
    struct Revocation: Equatable {
        enum Status {
            case pending
            case confirmed
            case withdrawn
        }

        let skill: SkillOperatorClient.ActivatedSkill
        let status: Status
    }

    @MainActor
    @Observable
    final class Selection: Identifiable {
        let id = UUID()
        let client: SkillOperatorClient
        let skill: SkillOperatorClient.ActivatedSkill
        private(set) var stopped = false

        init(client: SkillOperatorClient, skill: SkillOperatorClient.ActivatedSkill) {
            self.client = client
            self.skill = skill
        }

        func stop() { stopped = true }
    }

    private(set) var selection: Selection?
    private(set) var revocation: Revocation?

    func select(_ client: SkillOperatorClient, _ skill: SkillOperatorClient.ActivatedSkill) {
        guard revocation?.skill != skill else { return }
        selection = Selection(client: client, skill: skill)
    }

    func stop(_ skill: SkillOperatorClient.ActivatedSkill) {
        if selection?.skill == skill { selection?.stop() }
        if revocation?.skill != skill { revocation = Revocation(skill: skill, status: .pending) }
    }

    func confirmRevocation(_ skill: SkillOperatorClient.ActivatedSkill) {
        dismiss(skill)
        revocation = Revocation(skill: skill, status: .confirmed)
    }

    func confirmWithdrawal(_ skill: SkillOperatorClient.ActivatedSkill) {
        dismiss(skill)
        revocation = Revocation(skill: skill, status: .withdrawn)
    }

    func dismiss(_ skill: SkillOperatorClient.ActivatedSkill) {
        if selection?.skill == skill { selection = nil }
    }

    func clearSelection(for client: SkillOperatorClient) {
        if let selection, selection.client.identity == client.identity { self.selection = nil }
    }
}

@MainActor
struct InstalledSkillWorkbench: View {
    private struct Output {
        let snapshot: ManualSnapshot
        let text: String
    }

    private enum Failure: Error {
        case staleContext
    }

    let selection: InstalledSkillSession.Selection
    let isReady: Bool
    let contextExpiry: Date?
    let currentSnapshot: () -> ManualSnapshot?
    let session: InstalledSkillSession
    @State private var output: Output?
    @State private var status: String?
    @State private var task: Task<Void, Never>?

    private var skill: SkillOperatorClient.ActivatedSkill { selection.skill }
    private var isActive: Bool {
        session.selection?.id == selection.id && !selection.stopped && skill.isCurrent(at: Date())
    }
    private var canRun: Bool { isActive && isReady && InstalledSkillOnDeviceModel.isAvailable }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(heading).font(.headline)
            Text("\(skill.pin.name) \(skill.pin.version) · \(actionTitle)")
                .accessibilityIdentifier("installedSkillIdentity")
            if !InstalledSkillOnDeviceModel.isAvailable {
                Text("這台裝置目前無法使用 Apple 裝置端模型。")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("installedSkillModelUnavailable")
            } else if !isReady {
                Text("先在助理確認一段對話，再使用這個技能。")
                    .foregroundStyle(.secondary)
            }

            Button(actionTitle, systemImage: "sparkles", action: run)
                .buttonStyle(.borderedProminent)
                .disabled(!canRun || task != nil)
                .accessibilityIdentifier("installedSkillRun")
            if task != nil { ProgressView() }
            if let output, isReady, isActive {
                Text(output.text)
                    .privacySensitive()
                    .accessibilityIdentifier("installedSkillResult")
                if skill.action == .reply {
                    Button("複製回覆草稿") { copy(output) }
                        .disabled(task != nil)
                        .accessibilityIdentifier("installedSkillCopy")
                }
            }
            if let status {
                Text(status)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("installedSkillStatus")
            }
            Button(selection.stopped ? "重試撤銷技能授權" : "停用技能", role: .destructive, action: deactivate)
                .accessibilityIdentifier("installedSkillDeactivate")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .task(id: skill.expiresAt) {
            do { try await Task.sleep(for: .seconds(max(0, skill.expiresAt.timeIntervalSinceNow))) }
            catch { return }
            invalidate()
            status = "技能授權已到期，請重新審查。"
        }
        .onChange(of: isReady) { _, ready in
            if !ready { invalidateContext() }
        }
        .onChange(of: contextExpiry) { _, _ in invalidateContext() }
        .onReceive(NotificationCenter.default.publisher(for: SnapshotStore.modelScopeDidChange)) { _ in
            invalidateContext()
        }
        .onDisappear { invalidate() }
    }

    private var actionTitle: String {
        switch skill.action {
        case .reply: "產生回覆草稿"
        case .understand: "理解對話"
        case .review: "檢查對話"
        }
    }

    private var heading: String {
        if !skill.isCurrent(at: Date()) { return "技能授權目前無效" }
        return selection.stopped ? "已停止使用技能" : "已啟用技能"
    }

    private func run() {
        guard canRun, let snapshot = currentSnapshot(), snapshot.revision != nil else { return }
        output = nil
        perform {
            try await selection.client.validateActivation(skill)
            try requireCurrent(snapshot)
            let text = try await InstalledSkillOnDeviceModel.run(
                excerpt: snapshot.text, guidance: skill.guidance, action: skill.action
            )
            try await selection.client.validateActivation(skill)
            try requireCurrent(snapshot)
            output = Output(snapshot: snapshot, text: text)
        }
    }

    private func copy(_ result: Output) {
        guard skill.action == .reply, isReady, isActive else { return }
        perform {
            try await selection.client.validateActivation(skill)
            try requireCurrent(result.snapshot)
            UIPasteboard.general.setItems(
                [[UTType.plainText.identifier: result.text]],
                options: [.localOnly: true, .expirationDate: min(skill.expiresAt, result.snapshot.expiresAt)]
            )
            status = "已複製草稿。"
        }
    }

    private func deactivate() {
        invalidate()
        session.stop(skill)
        if Date() >= skill.expiresAt {
            session.dismiss(skill)
            return
        }
        perform {
            try await selection.client.deactivate(skill)
            try Task.checkCancellation()
            session.confirmRevocation(skill)
        }
    }

    private func requireCurrent(_ snapshot: ManualSnapshot) throws {
        try Task.checkCancellation()
        guard isActive, currentSnapshot() == snapshot else { throw Failure.staleContext }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard task == nil else { return }
        status = nil
        task = Task {
            do {
                try await operation()
            } catch {
                guard !Task.isCancelled else { return }
                output = nil
                if case SkillOperatorClient.Failure.skillWithdrawn = error {
                    if session.selection?.id == selection.id { session.confirmWithdrawal(skill) }
                } else if selection.stopped {
                    status = "已停止使用。可重試撤銷配對服務的授權。"
                } else if let modelError = error as? InstalledSkillOnDeviceModel.Failure {
                    status = modelError.errorDescription
                } else {
                    status = "無法完成。請重新確認對話和技能授權。"
                }
            }
            if !Task.isCancelled { task = nil }
        }
    }

    private func invalidateContext() {
        if !selection.stopped { invalidate() }
    }

    private func invalidate() {
        task?.cancel()
        task = nil
        output = nil
        status = nil
    }
}
#endif
