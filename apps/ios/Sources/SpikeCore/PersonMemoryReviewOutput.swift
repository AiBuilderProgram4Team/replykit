import Foundation

struct PersonMemoryReviewInput {
    enum Coverage: String, Encodable, Sendable {
        case savedExcerpt, confirmedTextQuotation, confirmedImageQuotation
    }

    struct Source: Sendable {
        let recordID: UUID
        let recordedAt: Date
        let coverage: Coverage
        let text: String

        var lines: [String] { text.components(separatedBy: "\n") }
    }

    enum Failure: Error, Equatable {
        case emptyEvidence, inputTooLarge
    }

    struct Line: Encodable {
        private enum CodingKeys: String, CodingKey { case lineID, text }

        let lineID: Int
        let sourceNumber: Int
        let text: String
    }

    private struct PromptSource: Encodable {
        let number: Int
        let recordGroup: Int
        let savedAt: Date
        let coverage: Coverage
        let lines: [Line]
    }

    let prompt: String

    static func numberedLines(in sources: [Source]) -> [Line] {
        var lines: [Line] = []
        for (sourceOffset, source) in sources.enumerated() {
            for line in source.lines {
                lines.append(.init(lineID: lines.count + 1, sourceNumber: sourceOffset + 1, text: line))
            }
        }
        return lines
    }

    init(sources: [Source]) throws {
        guard !sources.isEmpty else { throw Failure.emptyEvidence }
        guard sources.count <= 40 else { throw Failure.inputTooLarge }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        var groups: [UUID: Int] = [:]
        let linesBySource = Dictionary(grouping: Self.numberedLines(in: sources), by: \.sourceNumber)
        let promptSources = sources.enumerated().map { offset, source in
            let number = offset + 1
            let group = groups[source.recordID, default: number]
            groups[source.recordID] = group
            return PromptSource(number: number, recordGroup: group, savedAt: source.recordedAt,
                                coverage: source.coverage, lines: linesBySource[number, default: []])
        }
        let payload = try encoder.encode(promptSources)
        guard payload.count <= 6_000 else { throw Failure.inputTooLarge }
        prompt = String(decoding: payload, as: UTF8.self)
    }
}

struct PersonMemoryReviewOutput: Sendable {
    enum Topic: String, Sendable {
        case timing, preference, boundary
    }

    struct Interpretation: Sendable {
        let reading: String
        let uncertainty: String
    }

    struct Candidate {
        let topic: Topic
        let lineIDs: [Int]
        let interpretation: Interpretation?

        init(topic: Topic, lineIDs: [Int], interpretation: Interpretation? = nil) {
            self.topic = topic
            self.lineIDs = lineIDs
            self.interpretation = interpretation
        }
    }

    struct Finding: Sendable {
        let topic: Topic
        let statement: String
        let evidenceNumbers: [Int]
        private let interpretation: Interpretation?

        var reading: String? { interpretation?.reading }
        var uncertainty: String? { interpretation?.uncertainty }

        fileprivate init(topic: Topic, statement: String, evidenceNumbers: [Int], interpretation: Interpretation?) {
            self.topic = topic
            self.statement = statement
            self.evidenceNumbers = evidenceNumbers
            self.interpretation = interpretation
        }
    }

    let findings: [Finding]

    init?(validating candidates: [Candidate], against sources: [PersonMemoryReviewInput.Source]) {
        guard candidates.count <= 3 else { return nil }
        var findings: [Finding] = []
        var displayedLines: Set<Int> = []
        let lines = PersonMemoryReviewInput.numberedLines(in: sources)
        for candidate in candidates {
            let ids = candidate.lineIDs
            guard (1...3).contains(ids.count), Set(ids).count == ids.count,
                  ids.allSatisfy({ $0 > 0 && $0 <= lines.count }) else { return nil }

            let citedLines = ids.filter { displayedLines.insert($0).inserted }.map { lines[$0 - 1] }
            guard !citedLines.isEmpty else { continue }
            let quotations = citedLines.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard quotations.allSatisfy({ quotation in
                !quotation.isEmpty && quotation.unicodeScalars.allSatisfy { $0.properties.generalCategory != .control }
            }) else { return nil }
            var seen: Set<Int> = []
            findings.append(.init(topic: candidate.topic, statement: quotations.joined(separator: "\n"),
                                  evidenceNumbers: citedLines.map(\.sourceNumber).filter { seen.insert($0).inserted },
                                  interpretation: candidate.interpretation))
        }
        self.findings = findings
    }
}
