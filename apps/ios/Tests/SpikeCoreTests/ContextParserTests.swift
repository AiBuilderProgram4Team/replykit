import CoreGraphics
import CoreText
import Foundation
import XCTest
@testable import SpikeCore

final class ContextParserTests: XCTestCase {
    private let frameID = UUID()
    private let scopeID = UUID()

    func testOrdersLinesPreservesRepetitionAndAbstainsOnAmbiguity() throws {
        let draft = try ContextParser.parse(lines: [
            line("Again", x: 0.76, y: 0.19),
            line("Centered", x: 0.42, y: 0.45),
            line("Again", x: 0.05, y: 0.75),
            line("Unclear", x: 0.06, y: 0.55, confidence: 0.21),
        ], frameID: frameID, layout: .otherOnLeft)
        XCTAssertEqual(draft.messages.map(\.text), ["Again", "Unclear", "Centered", "Again"])
        XCTAssertEqual(draft.messages.map(\.speaker), [.other, .unknown, .unknown, .me])
        XCTAssertEqual(draft.messages.map(\.order), [0, 1, 2, 3])
        XCTAssertEqual(Set(draft.messages.map(\.id)).count, 4)
        XCTAssertTrue(draft.messages.allSatisfy { $0.sourceRef.hasPrefix(frameID.uuidString) })
    }

    func testUnknownLayoutCannotImplySpeakerEvenWithHighConfidence() throws {
        let draft = try ContextParser.parse(lines: [line("Maybe a chat", x: 0.04, y: 0.7)], frameID: frameID)
        XCTAssertEqual(draft.messages.first?.speaker, .unknown)
    }

    func testCorrectionPreservesProvenanceAndConfirmationKeepsRecipientUnverified() throws {
        var draft = try ContextParser.parse(lines: [line("QCR", x: 0.4, y: 0.7)], frameID: frameID)
        let source = try XCTUnwrap(draft.messages.first)
        try draft.correct(message: source.id, text: "OCR", speaker: .other)
        let confirmed = try confirm(draft)
        XCTAssertEqual(confirmed["conversation_id"] as? String, scopeID.uuidString)
        XCTAssertEqual(confirmed["session_id"] as? String, scopeID.uuidString)
        XCTAssertEqual(confirmed["observed_at"] as? String, "2027-01-15T08:00:00Z")
        XCTAssertEqual(confirmed["history_complete"] as? Bool, false)
        XCTAssertEqual(confirmed["recipient_verified"] as? Bool, false)
        let messages = try XCTUnwrap(confirmed["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.first?["text"] as? String, "OCR")
        XCTAssertEqual(messages.first?["speaker"] as? String, "other")
        XCTAssertEqual(messages.first?["id"] as? String, source.id.uuidString)
        XCTAssertEqual(messages.first?["source_ref"] as? String, source.sourceRef)
    }

    func testRejectsOutOfBoundsInputsAndCorrections() throws {
        XCTAssertThrowsError(try ContextParser.parse(
            lines: Array(repeating: line("Burst", x: 0.08, y: 0.5), count: 201),
            frameID: frameID
        ))
        XCTAssertThrowsError(try ContextParser.parse(
            lines: [line("Out of frame", x: -0.01, y: 0.5)], frameID: frameID
        ))
        var draft = try ContextParser.parse(lines: [line("Readable", x: 0.05, y: 0.7)], frameID: frameID)
        let message = try XCTUnwrap(draft.messages.first)
        XCTAssertThrowsError(try draft.correct(message: UUID(), text: "Wrong id", speaker: .other))
        XCTAssertThrowsError(try draft.correct(message: message.id, text: " ", speaker: .other))
        XCTAssertThrowsError(try draft.correct(message: message.id, text: String(repeating: "你", count: 2_000), speaker: .other))
        XCTAssertEqual(draft.messages.first?.text, "Readable")
        XCTAssertThrowsError(try confirm(draft, version: -1))
        XCTAssertThrowsError(try confirm(draft, observedAt: Date(timeIntervalSince1970: .infinity)))
        XCTAssertThrowsError(try confirm(draft, observedAt: Date(timeIntervalSince1970: 1e180)))
        XCTAssertThrowsError(try confirm(draft, draftText: String(repeating: "é", count: 8_001)))
    }

    func testVisionCropsOutUnselectedTopAndBottomText() throws {
        let image = try SyntheticFrame.render(lines: [
            .init("OUTSIDE TOP", speaker: .unknown, y: 850),
            .init("Region selected", speaker: .other, y: 450),
            .init("OUTSIDE BOTTOM", speaker: .unknown, y: 60),
        ])
        let crop = CGRect(x: 0, y: 180, width: 1000, height: 470)
        let draft = try ContextParser.scan(image: image, region: crop, frameID: frameID, layout: .otherOnLeft)
        XCTAssertEqual(draft.messages.map(\.text), ["Region selected"])
        XCTAssertEqual(draft.messages.map(\.speaker), [.other])
        let top = try ContextParser.scan(
            image: image, region: CGRect(x: 0, y: 0, width: 1000, height: 240), frameID: frameID
        )
        XCTAssertEqual(top.messages.map(\.text), ["OUTSIDE TOP"])
        XCTAssertThrowsError(try ContextParser.scan(
            image: image, region: CGRect(x: -1, y: 0, width: 40, height: 40), frameID: frameID
        ))
        XCTAssertThrowsError(try ContextParser.scan(
            image: image, region: CGRect(x: 0.5, y: 0, width: 40, height: 40), frameID: frameID
        ))
    }

    private func line(_ text: String, x: CGFloat, y: CGFloat, confidence: Float = 0.98) -> RecognizedLine {
        RecognizedLine(text: text, bounds: CGRect(x: x, y: y, width: 0.16, height: 0.06), confidence: confidence)
    }

    private func confirm(
        _ draft: ContextDraft, version: Int = 4,
        observedAt: Date = Date(timeIntervalSince1970: 1_800_000_000), draftText: String = ""
    ) throws -> [String: Any] {
        let capsule = try draft.confirm(
            conversationID: scopeID, sessionID: scopeID, version: version, draftVersion: 2,
            observedAt: observedAt, draft: draftText
        )
        let data = try JSONEncoder().encode(capsule)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

enum SyntheticFrame {
    struct Line {
        let text: String
        let speaker: ContextSpeaker
        let y: CGFloat

        init(_ text: String, speaker: ContextSpeaker, y: CGFloat) {
            self.text = text
            self.speaker = speaker
            self.y = y
        }
    }

    enum RenderError: Error { case missingImage }

    static func render(lines: [Line], typeface: String = "Helvetica", size: CGFloat = 39) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: 1000, height: 1000, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw RenderError.missingImage }

        context.setFillColor(CGColor(red: 0.94, green: 0.95, blue: 0.96, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1000, height: 1000))
        let font = CTFontCreateWithName(typeface as CFString, size, nil)
        for fixture in lines {
            let attributed = CFAttributedStringCreate(nil, fixture.text as CFString, [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: CGColor(gray: 0.08, alpha: 1),
            ] as CFDictionary)!
            let text = CTLineCreateWithAttributedString(attributed)
            let width = CTLineGetTypographicBounds(text, nil, nil, nil)
            let x: CGFloat
            switch fixture.speaker {
            case .other: x = 48
            case .me: x = 952 - width
            case .unknown: x = (1000 - width) / 2
            }
            let color = fixture.speaker == .me
                ? CGColor(red: 0.78, green: 0.90, blue: 0.78, alpha: 1)
                : CGColor(gray: 1, alpha: 1)
            context.setFillColor(color)
            context.addPath(CGPath(roundedRect: CGRect(x: x - 14, y: fixture.y - 13, width: width + 28, height: size + 15),
                                   cornerWidth: 12, cornerHeight: 12, transform: nil))
            context.fillPath()
            context.textPosition = CGPoint(x: x, y: fixture.y)
            CTLineDraw(text, context)
        }
        guard let image = context.makeImage() else { throw RenderError.missingImage }
        return image
    }
}
