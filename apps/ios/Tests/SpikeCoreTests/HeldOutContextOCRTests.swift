import CoreGraphics
import Foundation
import XCTest
@testable import SpikeCore

final class HeldOutContextOCRTests: XCTestCase {
    private struct Fixture {
        let id: String
        let typeface: String
        let size: CGFloat
        let lines: [SyntheticFrame.Line]
    }

    private let heldOut = [
        Fixture(id: "hood-r2", typeface: "Helvetica", size: 38, lines: [
            .init("Can you wait here?", speaker: .other, y: 743),
            .init("Yes, until noon.", speaker: .me, y: 611),
            .init("Yesterday", speaker: .unknown, y: 498),
            .init("I found the ticket.", speaker: .other, y: 352),
        ]),
        Fixture(id: "platform-h7", typeface: "AvenirNext-Regular", size: 44, lines: [
            .init("Train 204", speaker: .me, y: 770),
            .init("Train 204", speaker: .other, y: 646),
            .init("Platform two?", speaker: .other, y: 486),
            .init("Platform two.", speaker: .me, y: 336),
        ]),
        Fixture(id: "weekend-k5", typeface: "PingFangTC-Regular", size: 40, lines: [
            .init("明天下午見", speaker: .other, y: 714),
            .init("我會提早到", speaker: .me, y: 565),
            .init("星期六", speaker: .unknown, y: 432),
            .init("謝謝你", speaker: .other, y: 285),
        ]),
    ]

    func testHeldOutVisionMetrics() throws {
        var errors = 0
        var expectedCharacters = 0
        var expectedLines = 0
        var observedLines = 0
        var correctlyLabeled = 0
        var missingLines = 0
        var extraLines = 0

        for fixture in heldOut {
            let lines = fixture.lines + [
                .init("NOT SELECTED", speaker: .unknown, y: 950),
                .init("PRIVATE SYNTHETIC FOOTER", speaker: .unknown, y: 45),
            ]
            let image = try SyntheticFrame.render(lines: lines, typeface: fixture.typeface, size: fixture.size)
            let actual = try ContextParser.scan(
                image: image, region: CGRect(x: 0, y: 140, width: 1000, height: 740),
                frameID: UUID(), layout: .otherOnLeft
            ).messages
            let expected = fixture.lines
            XCTAssertFalse(actual.contains { $0.text.contains("NOT SELECTED") || $0.text.contains("FOOTER") }, fixture.id)
            errors += editDistance(expected.map(\.text).joined(), actual.map(\.text).joined())
            expectedCharacters += expected.map { $0.text.count }.reduce(0, +)
            expectedLines += expected.count
            observedLines += actual.count
            var unmatched = Set(actual.indices)
            for line in expected {
                let expectedCenter = (line.y + fixture.size / 3) / 1000
                guard let closest = unmatched.min(by: {
                    let first = abs(actual[$0].bounds.midY - expectedCenter)
                    let second = abs(actual[$1].bounds.midY - expectedCenter)
                    return first == second ? $0 < $1 : first < second
                }), abs(actual[closest].bounds.midY - expectedCenter) <= 0.04
                else {
                    missingLines += 1
                    continue
                }
                unmatched.remove(closest)
                if line.speaker == actual[closest].speaker { correctlyLabeled += 1 }
            }
            extraLines += unmatched.count
        }

        let accuracyDenominator = expectedLines + extraLines
        print("U03 CER \(errors)/\(expectedCharacters); speaker \(correctlyLabeled)/\(accuracyDenominator);"
              + " frames \(heldOut.count); expected \(expectedLines); observed \(observedLines);"
              + " missing \(missingLines); extra \(extraLines)")
        XCTAssertGreaterThan(observedLines, 0)
    }

    private func editDistance<T: Equatable>(_ a: [T], _ b: [T]) -> Int {
        var costs = Array(0...b.count)
        for (row, left) in a.enumerated() {
            var previous = costs[0]
            costs[0] = row + 1
            for (column, right) in b.enumerated() {
                let above = costs[column + 1]
                costs[column + 1] = min(above + 1, costs[column] + 1, previous + (left == right ? 0 : 1))
                previous = above
            }
        }
        return costs.last ?? 0
    }

    private func editDistance(_ a: String, _ b: String) -> Int {
        editDistance(Array(a), Array(b))
    }

}
