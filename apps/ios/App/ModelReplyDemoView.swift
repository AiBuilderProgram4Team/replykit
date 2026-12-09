#if DEBUG && targetEnvironment(simulator)
import SwiftUI

struct ModelReplyDemoView: View {
    private enum ReplyState {
        case idle
        case loading(UUID)
        case result(ModelReplyDemo.Preview)
        case unavailable
    }

    let demo: ModelReplyDemo
    @Environment(\.scenePhase) private var scenePhase
    @State private var state = ReplyState.idle

    private var pendingRequest: UUID? {
        if case let .loading(requestID) = state { return requestID }
        return nil
    }

    private var expiry: Date? {
        if case let .result(preview) = state { return preview.expiresAt }
        return nil
    }

    var body: some View {
        Form {
            Section {
                Text("Use the built-in practice conversation to test the model connection.")
                Button("Generate practice replies") { state = .loading(UUID()) }
                    .accessibilityIdentifier("runModelReplyDemo")
                    .disabled(pendingRequest != nil)
            }
            switch state {
            case .idle:
                EmptyView()
            case .loading:
                Section {
                    ProgressView("Generating…")
                    Button("Cancel") { state = .idle }
                }
            case .unavailable:
                Section {
                    Text("The demo could not return a valid reply.")
                        .accessibilityIdentifier("modelReplyDemoError")
                }
            case let .result(preview):
                if preview.expiresAt > Date() {
                    Section {
                        Text(preview.source == .fixture ? "Synthetic fixture" : "OpenRouter · GPT-5.4 mini")
                            .accessibilityIdentifier("modelReplyDemoResult")
                        if preview.candidates.isEmpty {
                            Text("No practice replies were offered.")
                        }
                        ForEach(preview.candidates.indices, id: \.self) { index in
                            let candidate = preview.candidates[index]
                            VStack(alignment: .leading, spacing: 6) {
                                Text(candidate.strategy).font(.headline)
                                Text(candidate.text)
                                Text(candidate.tradeoff).foregroundStyle(.secondary)
                            }
                        }
                    } header: {
                        Text("Practice replies")
                    }
                }
            }
        }
        .navigationTitle("Model reply demo")
        .task(id: pendingRequest) { [pendingRequest] in
            guard let requestID = pendingRequest else { return }
            do {
                let preview = try await demo.reply(for: requestID)
                guard self.pendingRequest == requestID, !Task.isCancelled else { return }
                state = .result(preview)
            } catch {
                guard self.pendingRequest == requestID, !Task.isCancelled else { return }
                state = .unavailable
            }
        }
        .task(id: expiry) { [expiry] in
            guard let expiry else { return }
            try? await Task.sleep(for: .seconds(max(expiry.timeIntervalSinceNow, 0)))
            guard self.expiry == expiry, !Task.isCancelled else { return }
            state = .idle
        }
        .onDisappear { state = .idle }
        .onChange(of: scenePhase) {
            if scenePhase != .active { state = .idle }
        }
    }
}
#endif
