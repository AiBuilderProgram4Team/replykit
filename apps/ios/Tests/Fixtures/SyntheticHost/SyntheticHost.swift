import SwiftUI
import UIKit

@main
struct SyntheticHost: App {
    @State private var message = ""
    @State private var otherMessage = ""

    init() {
        if ProcessInfo.processInfo.arguments.contains("--prepare-import-fixture") {
            let size = CGSize(width: 640, height: 260)
            let png = UIGraphicsImageRenderer(size: size).pngData { canvas in
                UIColor.white.setFill()
                canvas.fill(CGRect(origin: .zero, size: size))
                ("SYNTHETIC FILE TEST" as NSString).draw(
                    at: CGPoint(x: 40, y: 35),
                    withAttributes: [.font: UIFont.boldSystemFont(ofSize: 35), .foregroundColor: UIColor.black]
                )
                ("SYNTHETIC HIDDEN BOTTOM" as NSString).draw(
                    at: CGPoint(x: 40, y: 180),
                    withAttributes: [.font: UIFont.boldSystemFont(ofSize: 35), .foregroundColor: UIColor.black]
                )
            }
            let documents = URL.documentsDirectory
            do {
                try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
                try png.write(to: documents.appending(path: "ReplyKit-Synthetic-Context.png"), options: .atomic)
            } catch {
                fatalError("Could not create the synthetic import fixture.")
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            VStack(alignment: .leading, spacing: 20) {
                Text("Synthetic Chat").font(.title.bold())
                Text("Practice partner: Is 3 PM still okay?")
                if ProcessInfo.processInfo.arguments.contains("--prepare-keyboard-paste-fixture") {
                    Button("複製對話片段") {
                        UIPasteboard.general.setItems(
                            [["public.plain-text": "明天下午三點方便嗎？"]],
                            options: [.localOnly: true]
                        )
                    }
                    .accessibilityIdentifier("copyConversationFixture")
                    Button("複製空白片段") {
                        UIPasteboard.general.setItems(
                            [["public.plain-text": "  "]],
                            options: [.localOnly: true]
                        )
                    }
                    .accessibilityIdentifier("copyBlankConversationFixture")
                    TextField("另一個對話", text: $otherMessage)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("otherSyntheticComposer")
                }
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
