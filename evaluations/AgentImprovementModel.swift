import Foundation
import FoundationModels

@Generable
private struct Answer {
    @Guide(description: "Grounded advice with uncertainty where relevant, in the selected language.")
    var answer: String
    @Guide(description: "Only when requested, a standalone editable reply draft without commentary.")
    var replyDraft: String?
}

private struct Job: Decodable {
    let instructions: String
    let prompt: String
    let locale: String
}

private struct Result: Encodable {
    let status: String
    var answer: String? = nil
    var draft: String? = nil
}

@main
private enum DeviceAssistant {
    static func main() async throws {
        let model = SystemLanguageModel.default
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        while let line = readLine() {
            let job = try decoder.decode(Job.self, from: Data(line.utf8))
            let result: Result
            if model.availability != .available || !model.supportsLocale(Locale(identifier: job.locale)) {
                result = Result(status: "model_unavailable")
            } else {
                let session = LanguageModelSession(model: model, tools: [], instructions: job.instructions)
                do {
                    let reply = try await session.respond(
                        to: job.prompt, generating: Answer.self,
                        options: GenerationOptions(sampling: .greedy, maximumResponseTokens: 320)
                    ).content
                    result = Result(status: "ok", answer: reply.answer, draft: reply.replyDraft)
                } catch {
                    result = Result(status: "model_error")
                }
            }
            try FileHandle.standardOutput.write(contentsOf: encoder.encode(result) + Data([10]))
        }
    }
}
