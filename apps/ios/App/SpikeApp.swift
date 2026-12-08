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
    @State private var input = ""
    @State private var practice = ""
    @State private var expiresAt: Date?
    @State private var status = ""
    private let store = SnapshotStore.appGroupStore()

    var body: some View {
        NavigationStack {
            Form {
                Section("Manual context") {
                    Text("Paste or type only the text you want to stage. Staged context is available on this device for up to five minutes.")
                    TextEditor(text: $input)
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
            }
            .navigationTitle("Communication Spike")
            .onChange(of: scenePhase, initial: true) {
                if scenePhase == .active { refresh() }
            }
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
            expiresAt = nil
            status = "Staged context revoked."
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

    private func refresh() {
        guard let store else {
            status = "Shared storage is unavailable. Offline typing still works."
            return
        }
        do {
            let snapshot = try store.read(at: Date())
            expiresAt = snapshot?.expiresAt
            if snapshot == nil { try store.revoke() }
            status = snapshot == nil ? "No staged context." : "Staged for up to five minutes."
        } catch {
            expiresAt = nil
            status = "Could not read shared storage."
        }
    }
}
