import SwiftUI

struct LocalMemoryView: View {
    private enum Field: Hashable {
        case value, evidence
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
            Section("Conversation") {
                Button("New local conversation") { select(UUID()) }
                TextField("Existing conversation ID", text: $requestedID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Open local conversation") {
                    if let id = UUID(uuidString: requestedID) { select(id) }
                }
                .disabled(UUID(uuidString: requestedID) == nil)

                if scope != nil {
                    Text(conversationID).font(.caption.monospaced()).textSelection(.enabled)
                }
            }

            if scope != nil {
                Section("Local memory") {
                    if unavailable { Text("Local memory is unavailable. Try again.") }
                    if let consent {
                        LabeledContent("Expires", value: consent.expiresAt.formatted())
                        Button("Turn off and delete memory", role: .destructive) {
                            change { store, consent in try store.revoke(consent) }
                            clearEditor()
                        }
                    } else if !unavailable {
                        Text("Local memory is off.")
                        Button("Enable local memory", action: enable)
                        Text("Stores preferences you enter here on this device for up to seven days.")
                    }
                }
            }

            if consent != nil {
                Section(editingID == nil ? "New preference" : "Edit preference") {
                    TextField("Preference", text: $value)
                        .focused($editingField, equals: .value)
                        .accessibilityIdentifier("preferenceValue")
                    if editingID == nil {
                        TextField("Evidence", text: $evidence)
                            .focused($editingField, equals: .evidence)
                            .accessibilityIdentifier("preferenceEvidence")
                    }
                    Button("Save preference", action: save)
                        .disabled(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                  (editingID == nil && evidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                    if editingID != nil { Button("Cancel edit", action: clearEditor) }
                }

                if !preferences.isEmpty {
                    Section("Saved preferences") {
                        ForEach(preferences, id: \.id) { preference in
                            Text(preference.value)
                            Text(preference.evidenceNote).foregroundStyle(.secondary)
                            Button("Edit preference") {
                                editingID = preference.id
                                value = preference.value
                            }
                            Button("Delete evidence and preference", role: .destructive) {
                                change { store, consent in try store.deleteEvidence(preference.evidenceID, for: consent) }
                                clearEditor()
                            }
                        }
                    }
                }
            }

            Section {
                Button("Delete all local memory", role: .destructive) { showingResetConfirmation = true }
                    .accessibilityIdentifier("resetLocalMemory")
                if resetFailed { Text("Local memory reset did not finish. Try again.") }
            }
        }
        .navigationTitle("Local memory")
        .alert("Delete all local memory?", isPresented: $showingResetConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Delete all memory", role: .destructive, action: reset)
        } message: {
            Text("This deletes saved preferences and evidence for every local conversation.")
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
