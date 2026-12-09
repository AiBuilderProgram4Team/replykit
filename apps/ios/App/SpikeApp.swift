import SwiftUI
import UIKit
import UniformTypeIdentifiers

@main
struct SpikeApp: App {
    var body: some Scene {
        WindowGroup {
            ManualContextView()
        }
    }
}

private struct ManualContextView: View {
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var isStagingText: Bool
    #if DEBUG && targetEnvironment(simulator)
    private let modelReplyDemo = ModelReplyDemo(environment: ProcessInfo.processInfo.environment)
    #endif
    @State private var input = ""
    @State private var practice = ""
    @State private var expiresAt: Date?
    @State private var status = ""
    @State private var assistance = OfflineAssistance()
    @State private var canRequestAssistance = false
    @State private var suggestionCopied = false
    #if DEBUG
    @State private var replyDuration: Duration?
    #endif
    private let store = SnapshotStore.appGroupStore()
    private let privacyPolicyURL = PrivacyPolicyLink.url(
        from: Bundle.main.object(forInfoDictionaryKey: "CommunicationPrivacyPolicyURL") as? String
    )

    var body: some View {
        NavigationStack {
            Form {
                if let privacyPolicyURL {
                    Section {
                        Link("Privacy policy", destination: privacyPolicyURL)
                            .accessibilityIdentifier("privacyPolicy")
                    }
                }
                Section("Manual context") {
                    Text("Paste or type only the text you want to stage. Staged context is available on this device for up to five minutes.")
                    TextEditor(text: $input)
                        .focused($isStagingText)
                        .frame(minHeight: 100)
                        .accessibilityLabel("Context to stage")
                    Button("Stage context", action: stage)
                        .disabled(input.isEmpty || store == nil)
                    Button("Revoke staged context", action: revoke)
                        .disabled(store == nil)
                    Text(status)
                        .accessibilityIdentifier("contextStatus")
                }
                Section("Copy-only fallback") {
                    Text("The recipient is unverified. Check the destination before pasting.")
                    Button("Copy staged text", action: copy)
                        .disabled(expiresAt == nil)
                }
                Section("Offline keyboard practice") {
                    TextField("Practice message", text: $practice)
                        .accessibilityIdentifier("practiceMessage")
                }
                Section {
                    NavigationLink("Local memory") { LocalMemoryView() }
                        .accessibilityIdentifier("localMemory")
                    NavigationLink("Local session") { LocalSessionView() }
                        .accessibilityIdentifier("localSession")
                    #if DEBUG && targetEnvironment(simulator)
                    if let modelReplyDemo {
                        NavigationLink("Model reply demo") { ModelReplyDemoView(demo: modelReplyDemo) }
                            .accessibilityIdentifier("modelReplyDemo")
                    }
                    #endif
                }
                Section("Offline suggestions") {
                    Text("Choose the same action as in the keyboard. The recipient is unverified, so check the destination before pasting.")
                    ForEach(AssistanceAction.allCases, id: \.self) { action in
                        Button(action.rawValue) { request(action) }
                            .disabled(!canRequestAssistance)
                    }
                    switch assistance.state {
                    case let .result(suggestion):
                        switch suggestion.answer {
                        case let .reply(primary, _):
                            Text(primary.strategy).font(.headline)
                            Text(primary.text).accessibilityIdentifier("offlineSuggestion")
                            Text(primary.tradeoff)
                        case let .understand(fact, unknown):
                            LabeledContent("Observed", value: fact)
                                .accessibilityIdentifier("offlineSuggestion")
                            LabeledContent("Unknown", value: unknown)
                        case let .review(guidance):
                            Text(guidance).accessibilityIdentifier("offlineSuggestion")
                        }
                        Button("Copy suggestion") { copySuggestion() }
                        if case let .reply(_, alternate) = suggestion.answer {
                            Text(alternate.strategy).font(.headline)
                            Text(alternate.text)
                            Text(alternate.tradeoff)
                            Button("Copy alternative") { copySuggestion(alternate: true) }
                        }
                        if suggestionCopied { Text("Suggestion copied.") }
                        Button("Cancel suggestion") { assistance.cancel() }
                        #if DEBUG
                        if suggestion.action == .reply, let replyDuration {
                            Text("Local reply \(replyDuration.formatted(.units(allowed: [.milliseconds], fractionalPart: .show(length: 2))))")
                                .font(.caption)
                                .accessibilityIdentifier("localReplyDuration")
                        }
                        #endif
                    case .cancelled:
                        Text("Suggestion cancelled.")
                    case .contextChanged:
                        Text("Context changed. Choose an action again.")
                    case .idle:
                        EmptyView()
                    }
                }
            }
            .navigationTitle("Communication Spike")
            .onChange(of: scenePhase, initial: true) {
                if scenePhase == .active {
                    refresh()
                } else {
                    assistance = OfflineAssistance()
                }
            }
            .onChange(of: input) { invalidateAssistanceAfterEdit() }
            .onChange(of: practice) { invalidateAssistanceAfterEdit() }
            .task(id: expiresAt) {
                guard let expiresAt else { return }
                let delay = max(expiresAt.timeIntervalSinceNow, 0)
                do {
                    try await Task.sleep(for: .seconds(delay))
                } catch {
                    return
                }
                refresh()
            }
        }
    }

    private func stage() {
        guard let store else { return }
        do {
            try store.stage(input, at: Date())
            input = ""
            isStagingText = false
            refresh()
        } catch SnapshotStore.StagingError.invalidText {
            status = "Use nonblank text up to 8,192 UTF-8 bytes."
        } catch {
            status = "Could not stage context."
        }
    }

    private func revoke() {
        guard let store else { return }
        do {
            try store.revoke()
            input = ""
            isStagingText = false
            expiresAt = nil
            status = "Staged context revoked."
            updateAssistance(snapshot: nil)
        } catch {
            status = "Could not revoke context. Try again."
        }
    }

    private func copy() {
        guard let store else { return }
        do {
            guard let snapshot = try store.read(at: Date()) else {
                refresh()
                return
            }
            UIPasteboard.general.setItems(
                [[UTType.plainText.identifier: snapshot.text]],
                options: [.localOnly: true, .expirationDate: snapshot.expiresAt]
            )
            status = "Copied. Check the destination before pasting."
        } catch {
            status = "Could not copy context."
        }
    }

    private func request(_ action: AssistanceAction) {
        suggestionCopied = false
        #if DEBUG
        let start = ContinuousClock.now
        #endif
        let snapshot = try? store?.read(at: Date())
        assistance.request(action, snapshot: snapshot, at: Date())
        updateAssistance(snapshot: snapshot)
        #if DEBUG
        replyDuration = action == .reply ? start.duration(to: .now) : nil
        #endif
    }

    private func copySuggestion(alternate: Bool = false) {
        let snapshot = try? store?.read(at: Date())
        guard let suggestion = assistance.copy(snapshot: snapshot, at: Date()) else {
            updateAssistance(snapshot: snapshot)
            return
        }
        let text: String
        if alternate {
            guard case let .reply(_, candidate) = suggestion.answer else { return }
            text = candidate.text
        } else {
            text = suggestion.text
        }
        UIPasteboard.general.setItems(
            [[UTType.plainText.identifier: text]],
            options: [.localOnly: true, .expirationDate: suggestion.expiresAt]
        )
        suggestionCopied = true
    }

    private func invalidateAssistanceAfterEdit() {
        if case .result = assistance.state { assistance.cancel() }
    }

    private func updateAssistance(snapshot: ManualSnapshot?) {
        let now = Date()
        canRequestAssistance = OfflineAssistance.canRequest(snapshot: snapshot, at: now)
        assistance.recheck(snapshot: snapshot, at: now)
    }

    private func refresh() {
        guard let store else {
            status = "Shared storage is unavailable. Offline typing still works."
            updateAssistance(snapshot: nil)
            return
        }
        do {
            let snapshot = try store.read(at: Date())
            expiresAt = snapshot?.expiresAt
            updateAssistance(snapshot: snapshot)
            if snapshot == nil { try store.revoke() }
            status = snapshot == nil ? "No staged context." : "Staged for up to five minutes."
        } catch {
            expiresAt = nil
            status = "Could not read shared storage."
            updateAssistance(snapshot: nil)
        }
    }
}
