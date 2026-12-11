import SwiftUI

@MainActor
final class ScreenshotPeopleMemory: ObservableObject {
    struct Draft: Identifiable, Sendable {
        let id = UUID()
        let revision = UUID()
        let name: String
        let receiverKey: Data
    }

    struct Selection: Sendable {
        fileprivate let generation: UUID
        fileprivate let target: Target
        fileprivate let capturedAt: Date
    }

    fileprivate enum Target: Sendable {
        case existing(ScreenshotPersonGrant)
        case new(Draft)

        var id: UUID {
            switch self {
            case .existing(let grant): grant.id
            case .new(let draft): draft.id
            }
        }
    }

    @Published private var directory: ScreenshotPeopleDirectory?
    @Published private(set) var draft: Draft?
    @Published var selected: UUID? {
        didSet {
            if oldValue != selected {
                generation = UUID()
                notice = nil
            }
        }
    }
    @Published private(set) var notice: String?

    var people: [ScreenshotPersonGrant] { directory?.people ?? [] }
    var canAdd: Bool { directory != nil }
    var hasInbox: Bool { inbox != nil }

    private var generation = UUID()
    private let inbox = ScreenshotPeopleInbox()

    init() { reload() }

    func reload() {
        directory = try? inbox?.readDirectory(at: Date())
        if let draft, draft.receiverKey == directory?.receiverKey, draft.id == selected { return }
        draft = nil
        if !people.contains(where: { $0.id == selected }) { selected = nil }
    }

    func add(_ name: String) {
        guard let key = directory?.receiverKey, let name = ScreenshotPersonUpdate.normalizedPersonName(name) else {
            notice = "請輸入簡短的對象稱呼。"
            return
        }
        let new = Draft(name: name, receiverKey: key)
        draft = new
        selected = new.id
    }

    func captureSelection() -> Selection? {
        let now = Date()
        if let draft, draft.id == selected, draft.receiverKey == directory?.receiverKey {
            return Selection(generation: generation, target: .new(draft), capturedAt: now)
        }
        guard let grant = people.first(where: { $0.id == selected && now < $0.expiresAt }) else { return nil }
        return Selection(generation: generation, target: .existing(grant), capturedAt: now)
    }

    func clear() {
        selected = nil
        draft = nil
        generation = UUID()
        notice = nil
    }

    func saveConfirmed(_ selection: Selection, excerpt: String, sourceID: UUID) -> Bool {
        guard isCurrent(selection), let inbox else { return false }
        guard excerpt.utf8.count <= ScreenshotPersonUpdate.maxExcerptBytes else {
            notice = "這段文字超過本機儲存上限。請縮短片段後再儲存。"
            return false
        }
        let now = Date()
        do {
            switch selection.target {
            case .existing(let grant):
                let update = ScreenshotPersonUpdate(id: sourceID, personID: grant.id, revision: grant.revision,
                                                    recordedAt: now, observations: [], confirmedExcerpt: excerpt)
                try inbox.enqueue(update, for: grant, at: now)
                notice = "對話已加密暫存給 \(grant.label)。開啟 ReplyKit 後可查看。"
                return true
            case .new(let draft):
                let update = ScreenshotPersonUpdate(id: sourceID, personID: draft.id, revision: draft.revision,
                                                    recordedAt: now, observations: [], confirmedExcerpt: excerpt,
                                                    newPersonName: draft.name)
                try inbox.enqueue(update, for: nil, at: now, expectedReceiverKey: draft.receiverKey)
                notice = "新對象 \(draft.name) 和這次對話已加密暫存。開啟 ReplyKit 後可查看。"
                return true
            }
        } catch {
            notice = "這次未保存對話。請重新確認要儲存的對象。"
            return false
        }
    }

    func organize(for selection: Selection, excerpt: String, managedSummary: String?) async {
        guard case .existing(let grant) = selection.target, isCurrent(selection), let inbox else { return }
        do {
            let observations: [MemoryObservation]
            do {
                observations = try await PersonMemoryModel.organize(excerpt)
            } catch PersonMemoryModel.Failure.unavailable {
                guard let managedSummary, !managedSummary.isEmpty, managedSummary.utf8.count <= 420,
                      let quotation = excerpt.split(whereSeparator: \.isNewline).first(where: {
                          !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 300
                      }) else { return }
                observations = [.init(category: .other, summary: managedSummary, quotation: String(quotation))]
            }
            guard !Task.isCancelled, isCurrent(selection), !observations.isEmpty else { return }
            let now = Date()
            let update = ScreenshotPersonUpdate(id: UUID(), personID: grant.id,
                                                revision: grant.revision, recordedAt: now,
                                                observations: observations)
            try inbox.enqueue(update, for: grant, at: now)
            notice = "對話和記憶整理已加密暫存給 \(grant.label)。開啟 ReplyKit 後可查看。"
        } catch {
            if !Task.isCancelled, isCurrent(selection) { notice = "對話已加密暫存，這次的記憶整理未保存。" }
        }
    }

    private func isCurrent(_ selection: Selection) -> Bool {
        let now = Date()
        guard selection.generation == generation, selection.target.id == selected,
              selection.capturedAt <= now, now.timeIntervalSince(selection.capturedAt) <= 300 else { return false }
        switch selection.target {
        case .existing(let grant): return now < grant.expiresAt
        case .new(let draft): return draft.receiverKey == directory?.receiverKey
        }
    }
}

struct ScreenshotPeoplePicker: View {
    @ObservedObject var memory: ScreenshotPeopleMemory
    @State private var adding = false
    @State private var name = ""

    var body: some View {
        Group {
            if memory.canAdd {
                VStack(alignment: .leading, spacing: 8) {
                    if !memory.people.isEmpty || memory.draft != nil {
                        Picker("儲存到對象", selection: $memory.selected) {
                            Text("只分析").tag(Optional<UUID>.none)
                            ForEach(memory.people) { person in
                                Text(person.label).tag(Optional(person.id))
                            }
                            if let draft = memory.draft {
                                Text("\(draft.name)（新對象）").tag(Optional(draft.id))
                            }
                        }
                        .privacySensitive()
                        .accessibilityIdentifier("screenshotPeoplePicker")
                    }
                    Button("新增對象", systemImage: "person.badge.plus") { adding = true }
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("screenshotAddPerson")
                    if memory.selected != nil {
                        Text("確認後，會將這次取得的文字加密保存在這台裝置。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if memory.hasInbox {
                Text("先開啟 ReplyKit 一次，就能在這裡儲存到對象。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .onAppear { memory.reload() }
        .alert("新增對象", isPresented: $adding) {
            TextField("稱呼", text: $name)
            Button("新增並選取") {
                memory.add(name)
                name = ""
            }
            .disabled(ScreenshotPersonUpdate.normalizedPersonName(name) == nil)
            Button("取消", role: .cancel) { name = "" }
        } message: {
            Text("儲存這次對話時會建立對象。七天內，可繼續儲存你明確選取的片段，也可隨時撤銷。")
        }
    }
}
