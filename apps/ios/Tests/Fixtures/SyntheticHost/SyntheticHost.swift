import SwiftUI
import UIKit

@main
struct SyntheticHost: App {
    @State private var message = ""
    @State private var otherMessage = ""
    @State private var screenshotsToShare: [URL] = []
    @State private var screenshotShareFinished = false

    private let screenshotShareFixture = ProcessInfo.processInfo.arguments.contains("--prepare-share-reply-fixture")
    private let multiSectionScreenshot = ProcessInfo.processInfo.arguments.contains("--multi-section-screenshot")
    private let multipleScreenshots = ProcessInfo.processInfo.arguments.contains("--multiple-screenshots")

    init() {
        if ProcessInfo.processInfo.arguments.contains("--prepare-import-fixture") {
            let separatedBlocks = ProcessInfo.processInfo.arguments.contains("--separated-import-blocks")
            let size = CGSize(width: 640, height: separatedBlocks ? 420 : 260)
            let png = UIGraphicsImageRenderer(size: size).pngData { canvas in
                UIColor.white.setFill()
                canvas.fill(CGRect(origin: .zero, size: size))
                ("SYNTHETIC FILE TEST" as NSString).draw(
                    at: CGPoint(x: 40, y: 35),
                    withAttributes: [.font: UIFont.boldSystemFont(ofSize: 35), .foregroundColor: UIColor.black]
                )
                ("SYNTHETIC HIDDEN BOTTOM" as NSString).draw(
                    at: CGPoint(x: 40, y: separatedBlocks ? 310 : 180),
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
                if screenshotShareFixture {
                    ScreenshotReplyComposer().frame(height: 44)
                    Button("分享聊天截圖") {
                        screenshotsToShare = [makeScreenshot()]
                        if multipleScreenshots { screenshotsToShare.append(makeScreenshot(followUp: true)) }
                    }
                        .accessibilityIdentifier("shareChatScreenshot")
                    if screenshotShareFinished {
                        Text("已回到同一則對話").accessibilityIdentifier("sameChatAfterShare")
                    }
                } else {
                    TextField("Synthetic composer", text: $message)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("syntheticComposer")
                }
                Spacer()
            }
            .padding(26)
            .sheet(isPresented: Binding(
                get: { !screenshotsToShare.isEmpty },
                set: { if !$0 { screenshotsToShare = [] } }
            )) {
                if !screenshotsToShare.isEmpty {
                    ScreenshotActivity(urls: screenshotsToShare) { completed in
                        screenshotShareFinished = completed
                        screenshotsToShare = []
                    }
                }
            }
        }
    }

    private func makeScreenshot(followUp: Bool = false) -> URL {
        let size = multiSectionScreenshot ? CGSize(width: 760, height: 780) : CGSize(width: 640, height: 260)
        let format = UIGraphicsImageRendererFormat.default()
        if multiSectionScreenshot { format.scale = 1 }
        let png = UIGraphicsImageRenderer(size: size, format: format).pngData { canvas in
            UIColor.white.setFill()
            canvas.fill(CGRect(origin: .zero, size: size))
            if multiSectionScreenshot {
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: UIFont.boldSystemFont(ofSize: 32), .foregroundColor: UIColor.black
                ]
                for (leftText, rightText, top) in [("COFFEE TODAY", "AFTER LUNCH", 90.0), ("PROJECT UPDATE", "READY SOON", 500.0)] {
                    (leftText as NSString).draw(at: CGPoint(x: 60, y: top), withAttributes: attributes)
                    let incoming = rightText as NSString
                    let width = incoming.size(withAttributes: attributes).width
                    incoming.draw(at: CGPoint(x: 700 - width, y: top + 50), withAttributes: attributes)
                }
            } else {
                ((followUp ? "FOLLOW UP TOMORROW?" : "MEET AT THREE?") as NSString).draw(
                    at: CGPoint(x: 40, y: 40),
                    withAttributes: [.font: UIFont.boldSystemFont(ofSize: 44), .foregroundColor: UIColor.black]
                )
            }
        }
        let filename = followUp ? "Screenshot Reply Follow Up.png" : "Screenshot Reply Context.png"
        let url = URL.temporaryDirectory.appending(path: filename)
        do {
            try png.write(to: url, options: .atomic)
            return url
        } catch {
            fatalError("Could not create the screenshot reply fixture.")
        }
    }
}

private struct ScreenshotReplyComposer: UIViewRepresentable {
    func makeUIView(context: Context) -> UIStackView {
        let field = UITextField()
        field.borderStyle = .roundedRect
        field.text = "Hold this draft"
        field.accessibilityIdentifier = "syntheticComposer"
        field.pasteConfiguration = UIPasteConfiguration(forAccepting: NSString.self)

        let configuration = UIPasteControl.Configuration()
        configuration.displayMode = .iconOnly
        let paste = UIPasteControl(configuration: configuration)
        paste.target = field
        paste.accessibilityIdentifier = "pasteScreenshotReply"
        paste.widthAnchor.constraint(equalToConstant: 44).isActive = true

        let row = UIStackView(arrangedSubviews: [field, paste])
        row.spacing = 8
        return row
    }

    func updateUIView(_ uiView: UIStackView, context: Context) {}
}

private struct ScreenshotActivity: UIViewControllerRepresentable {
    let urls: [URL]
    let onCompletion: (Bool) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, completed, _, _ in onCompletion(completed) }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
