import Foundation
import XCTest
@testable import SpikeCore

final class PersonMemoryReviewOutputTests: XCTestCase {
    private let firstRecord = UUID()
    private let secondRecord = UUID()
    private let savedAt = Date(timeIntervalSince1970: 1_800_000_000)

    func testPromptIncludesEverySourceInOrderWithoutStableRecordIdentifiers() throws {
        let first = source("Friday at four?\nOutside the station.", recordID: firstRecord)
        let second = source("Please text instead.", recordID: secondRecord, offset: 1,
                            coverage: .confirmedImageQuotation)
        let another = source("No calls after nine.", recordID: firstRecord, coverage: .confirmedTextQuotation)
        let input = try PersonMemoryReviewInput(sources: [first, second, another])
        let items = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.prompt.utf8)) as? [[String: Any]])
        let lines = try items.map { try XCTUnwrap($0["lines"] as? [[String: Any]]) }

        XCTAssertEqual(items.map { $0["number"] as? Int }, [1, 2, 3])
        XCTAssertEqual(items.map { $0["recordGroup"] as? Int }, [1, 2, 1])
        XCTAssertEqual(lines.map { $0.compactMap { $0["text"] as? String }.joined(separator: "\n") },
                       [first.text, second.text, another.text])
        XCTAssertEqual(lines.map { $0.compactMap { $0["lineID"] as? Int } }, [[1, 2], [3], [4]])
        XCTAssertEqual(items.map { $0["coverage"] as? String },
                       ["savedExcerpt", "confirmedImageQuotation", "confirmedTextQuotation"])
        XCTAssertEqual(items.map { Set($0.keys) },
                       Array(repeating: ["number", "recordGroup", "lines", "savedAt", "coverage"], count: 3))
        XCTAssertEqual(items[0]["savedAt"] as? String, ISO8601DateFormatter().string(from: savedAt))
        XCTAssertFalse(input.prompt.contains(firstRecord.uuidString))
        XCTAssertFalse(input.prompt.contains(secondRecord.uuidString))
    }

    func testInputOverBudgetRejectsTheWholeSelection() throws {
        XCTAssertThrowsError(try PersonMemoryReviewInput(sources: [])) {
            XCTAssertEqual($0 as? PersonMemoryReviewInput.Failure, .emptyEvidence)
        }
        let escapedExcerpt = source(String(repeating: "\n", count: 3_200), recordID: firstRecord)
        XCTAssertThrowsError(try PersonMemoryReviewInput(sources: [escapedExcerpt])) {
            XCTAssertEqual($0 as? PersonMemoryReviewInput.Failure, .inputTooLarge)
        }
    }

    func testFindingsRejectMissingDuplicateOrInventedReferences() throws {
        let sources = [source("The meeting is at four.\n \nA\u{001B}B", recordID: firstRecord)]
        let observed = candidate(.timing, [1])
        for invalid in [candidate(.boundary, []), candidate(.boundary, [1, 1]),
                        candidate(.boundary, [0]), candidate(.boundary, [2]),
                        candidate(.boundary, [3]), candidate(.boundary, [4])] {
            XCTAssertNil(PersonMemoryReviewOutput(validating: [observed, invalid], against: sources))
        }
        let valid = try XCTUnwrap(PersonMemoryReviewOutput(validating: [observed], against: sources))
        XCTAssertEqual(valid.findings.first?.evidenceNumbers, [1])
        XCTAssertEqual(valid.findings.first?.topic, .timing)
        XCTAssertEqual(valid.findings.first?.statement, "The meeting is at four.")
    }

    func testAClaimWithNoEvidenceIsRejected() {
        XCTAssertNil(PersonMemoryReviewOutput(validating: [candidate(.timing, [1])], against: []))
    }

    func testFindingsReconstructExactLinesAcrossSourcesAndHideDuplicateLinesAcrossTopics() throws {
        let sources = [
            source("Meet at four.\nPlease only text.", recordID: firstRecord),
            source("My shift ends at five.", recordID: secondRecord, offset: 1),
        ]
        let result = try XCTUnwrap(PersonMemoryReviewOutput(validating: [
            candidate(.timing, [1, 3]),
            candidate(.boundary, [1, 2]),
        ], against: sources))
        XCTAssertEqual(result.findings.map(\.statement), ["Meet at four.\nMy shift ends at five.", "Please only text."])
        XCTAssertEqual(result.findings.map(\.evidenceNumbers), [[1, 2], [1]])
    }

    private func source(_ text: String, recordID: UUID, offset: TimeInterval = 0,
                        coverage: PersonMemoryReviewInput.Coverage = .savedExcerpt) -> PersonMemoryReviewInput.Source {
        .init(recordID: recordID, recordedAt: savedAt.addingTimeInterval(offset), coverage: coverage, text: text)
    }

    private func candidate(_ topic: PersonMemoryReviewOutput.Topic, _ lineIDs: [Int]) -> PersonMemoryReviewOutput.Candidate {
        .init(topic: topic, lineIDs: lineIDs)
    }
}
