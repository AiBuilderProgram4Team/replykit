import SwiftUI

@MainActor
final class ScreenshotPeopleMemory: ObservableObject {
    struct Selection: Sendable {
        fileprivate let generation: UUID
        fileprivate let grant: ScreenshotPersonGrant
        fileprivate let capturedAt: Date
    }

    @Published private(set) var people: [ScreenshotPersonGrant] = []
    @Published var selected: UUID? {
        didSet {
            if oldValue != selected {
                generation = UUID()
                notice = nil
            }
        }
    }
    @Published private(set) var notice: String?

    private var generation = UUID()
    private let inbox = ScreenshotPeopleInbox()

    init() { reload() }

    func reload() {
        people = (try? inbox?.readDirectory(at: Date()).people) ?? []
        if !people.contains(where: { $0.id == selected }) { selected = nil }
    }

    func captureSelection() -> Selection? {
        let now = Date()
        guard let grant = people.first(where: { $0.id == selected && now < $0.expiresAt }) else { return nil }
        return Selection(generation: generation, grant: grant, capturedAt: now)
    }

    func clear() {
        selected = nil
        generation = UUID()
        notice = nil
    }

    func organize(for selection: Selection?, excerpt: String, sourceID: UUID, managedSummary: String? = nil) async {
        guard let selection, isCurrent(selection), let inbox, !excerpt.isEmpty,
              excerpt.utf8.count <= 2_800 else { return }
        notice = "正在整理本機對象記憶…"
        do {
            let observations: [MemoryObservation]
            do {
                observations = try await PersonMemoryModel.organize(excerpt)
            } catch PersonMemoryModel.Failure.unavailable {
                guard let managedSummary, !managedSummary.isEmpty, managedSummary.utf8.count <= 420,
                      let quotation = excerpt.split(whereSeparator: \.isNewline).first(where: {
                          !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 300
                      }) else {
                    if isCurrent(selection) { notice = "這台裝置目前無法整理這段本機記憶。" }
                    return
                }
                observations = [.init(category: .other, summary: managedSummary, quotation: String(quotation))]
            }
            guard !Task.isCancelled, isCurrent(selection) else { return }
            guard !observations.isEmpty else {
                notice = "沒有找到可引用的項目，這次未保存記憶。"
                return
            }
            let now = Date()
            let update = ScreenshotPersonUpdate(id: sourceID, personID: selection.grant.id,
                                                revision: selection.grant.revision, recordedAt: now,
                                                observations: observations)
            try inbox.enqueue(update, for: selection.grant, at: now)
            notice = "已加密暫存給 \(selection.grant.label)。下次開啟 ReplyKit 後可在對象記憶中查看。"
        } catch {
            if !Task.isCancelled, isCurrent(selection) { notice = "這次未保存記憶，請確認授權後重試。" }
        }
    }

    private func isCurrent(_ selection: Selection) -> Bool {
        let now = Date()
        return selection.generation == generation && selection.grant.id == selected
            && selection.capturedAt <= now && now.timeIntervalSince(selection.capturedAt) <= 300
            && now < selection.grant.expiresAt
    }
}

struct ScreenshotPeoplePicker: View {
    @ObservedObject var memory: ScreenshotPeopleMemory

    var body: some View {
        Group {
            if !memory.people.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("整理到對象記憶", selection: $memory.selected) {
                        Text("只分析，不儲存").tag(Optional<UUID>.none)
                        ForEach(memory.people) { person in
                            Text(person.label).tag(Optional(person.id))
                        }
                    }
                    .privacySensitive()
                    .accessibilityIdentifier("screenshotPeoplePicker")
                    if memory.selected != nil {
                        Text("確認分析後會將有引用的整理結果加密保存在這台裝置。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .onAppear { memory.reload() }
    }
}
