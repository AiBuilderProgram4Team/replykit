import SwiftUI

@main
struct SyntheticHost: App {
    @State private var message = ""

    var body: some Scene {
        WindowGroup {
            VStack(alignment: .leading, spacing: 20) {
                Text("Synthetic Chat").font(.title.bold())
                Text("Practice partner: Is 3 PM still okay?")
                TextField("Synthetic composer", text: $message)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("syntheticComposer")
                Spacer()
            }
            .padding(26)
        }
    }
}
