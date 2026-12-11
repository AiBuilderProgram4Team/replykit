import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers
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

    func testScreenshotTranscriptKeepsReadingOrderAndOnlyMapsSidesAfterConfirmation() throws {
        let draft = try ContextParser.parse(lines: [
            line("週六可以。", x: 0.76, y: 0.64),
            line("週六見嗎？", x: 0.05, y: 0.80),
            line("今天", x: 0.42, y: 0.72),
            line("週六可以。", x: 0.05, y: 0.56, confidence: 0.21),
        ], frameID: frameID)
        let transcript = ScreenshotTranscript(frames: [draft.screenshotFrame])
        XCTAssertEqual(transcript.sections.count, 1)
        XCTAssertEqual(transcript.text(for: 0), "左側：週六見嗎？\n未確認：今天\n右側：週六可以。\n未確認：週六可以。")
        XCTAssertEqual(transcript.text(for: 0, rightIsMe: true), "對方：週六見嗎？\n未確認：今天\n我：週六可以。\n未確認：週六可以。")
    }

    func testScreenshotTranscriptDoesNotJoinSectionsAcrossLargeVisualGaps() throws {
        let draft = try ContextParser.parse(lines: [
            line("看展嗎？", x: 0.05, y: 0.88),
            line("星期六可以。", x: 0.76, y: 0.80),
            line("另一段對話", x: 0.05, y: 0.37),
            line("先回這一段。", x: 0.76, y: 0.29),
        ], frameID: frameID)
        let transcript = ScreenshotTranscript(frames: [draft.screenshotFrame])
        XCTAssertEqual(transcript.sections.count, 2)
        XCTAssertEqual(transcript.text(for: 0), "左側：看展嗎？\n右側：星期六可以。")
        XCTAssertEqual(transcript.text(for: 1), "左側：另一段對話\n右側：先回這一段。")
        XCTAssertNil(transcript.text(for: 2))

        let selection = try draft.confirmWithCoverage(
            conversationID: scopeID, sessionID: UUID(), version: 4, draftVersion: 0,
            observedAt: Date(timeIntervalSince1970: 1_800_000_000), draft: ""
        )
        let messages = selection.snapshot.messages
        XCTAssertEqual(selection.coverage.gaps, [
            .before(.outsideSelection),
            .between(after: messages[1].id, before: messages[2].id, reason: .uncertainAlignment),
            .after(.outsideSelection),
        ])
    }

    func testScreenshotTranscriptLeavesAnIsolatedLineUnmodified() throws {
        let draft = try ContextParser.parse(lines: [line("MEET AT THREE?", x: 0.05, y: 0.8)], frameID: frameID)
        XCTAssertEqual(ScreenshotTranscript(frames: [draft.screenshotFrame]).text(for: 0), "MEET AT THREE?")
    }

    func testSharedScreenshotSectionsKeepSourceOrderAndOriginalOCRUncertainty() throws {
        let firstImage = try ContextParser.parse(lines: [
            line("同一句", x: 0.05, y: 0.88),
            line("未讀清楚", x: 0.76, y: 0.80, confidence: 0.21),
            line("下方區塊", x: 0.05, y: 0.37),
        ], frameID: frameID)
        let secondImage = try ContextParser.parse(lines: [
            line("同一句", x: 0.05, y: 0.88),
        ], frameID: UUID())
        let transcript = ScreenshotTranscript(frames: [firstImage.screenshotFrame, secondImage.screenshotFrame])

        XCTAssertEqual(transcript.sections.count, 3)
        XCTAssertEqual(transcript.sections.map(\.source.screenshot), [1, 1, 2])
        XCTAssertEqual(transcript.sections.map(\.source.screenshotCount), [2, 2, 2])
        XCTAssertEqual(transcript.sections.map(\.source.section), [1, 2, 1])
        XCTAssertEqual(transcript.sections.map(\.source.sectionCount), [2, 2, 1])
        XCTAssertEqual(transcript.sections.map(\.source.uncertainLineCount), [1, 0, 0])
        XCTAssertEqual(transcript.text(for: 0), "左側：同一句\n未確認：未讀清楚")
        XCTAssertEqual(transcript.text(for: 1), "下方區塊")
        XCTAssertEqual(transcript.text(for: 2), "同一句")
        XCTAssertNil(transcript.section(at: 3))
    }

    func testCoverageDistinguishesOCRUncertaintyCorrectionAndMissingHistory() throws {
        var draft = try ContextParser.parse(lines: [
            line("合成訊息 A", x: 0.05, y: 0.8, confidence: 0.2),
            line("合成訊息 B", x: 0.05, y: 0.70),
            line("合成訊息 C", x: 0.05, y: 0.60),
        ], frameID: frameID)
        try draft.correct(message: draft.messages[2].id, text: "合成修正", speaker: .other)
        let selection = try draft.confirmWithCoverage(
            conversationID: scopeID, sessionID: UUID(), version: 4, draftVersion: 0,
            observedAt: Date(timeIntervalSince1970: 1_800_000_000), draft: ""
        )
        XCTAssertEqual(selection.coverage.observations.map(\.certainty), [.ocrUncertain, .unconfirmed, .confirmed])
        XCTAssertEqual(selection.snapshot.messages.map(\.speaker), [.unknown, .unknown, .other])
        XCTAssertEqual(selection.coverage.observations.map(\.sourceRef), selection.snapshot.messages.map(\.sourceRef))
        XCTAssertTrue(selection.coverage.matches(selection.snapshot))
        XCTAssertFalse(selection.coverage.historyComplete)
        XCTAssertEqual(selection.coverage.gaps.map(\.location), [.beforeSelection, .afterSelection])
        let encoded = try JSONEncoder().encode(selection.coverage)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("合成"))
    }

    func testCoverageRejectsReversedOrForeignGapAnchorsAndEditedSnapshot() throws {
        let draft = try ContextParser.parse(lines: [
            line("Same", x: 0.05, y: 0.8), line("Same", x: 0.05, y: 0.5),
        ], frameID: frameID)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let snapshot = try draft.confirm(
            conversationID: scopeID, sessionID: UUID(), version: 4, draftVersion: 0,
            observedAt: now, draft: ""
        )
        let earlier = snapshot.messages[0].id
        let later = snapshot.messages[1].id
        let certainty = [earlier: ContextCoverage.Certainty.unconfirmed, later: .unconfirmed]
        let valid = ContextCoverage.Gap.between(after: earlier, before: later, reason: .missingFrames)
        let reversed = ContextCoverage.Gap.between(after: later, before: earlier, reason: .missingFrames)
        let foreign = ContextCoverage.Gap.between(after: earlier, before: UUID(), reason: .missingFrames)
        let coverage = try XCTUnwrap(ContextCoverage(snapshot: snapshot, sourceMode: .snapshot,
                                                     certainties: certainty, gaps: [valid]))
        XCTAssertNil(ContextCoverage(snapshot: snapshot, sourceMode: .snapshot, certainties: certainty, gaps: [reversed]))
        XCTAssertNil(ContextCoverage(snapshot: snapshot, sourceMode: .snapshot, certainties: certainty, gaps: [foreign]))
        XCTAssertNil(ContextCoverage(snapshot: snapshot, sourceMode: .snapshot, certainties: certainty, gaps: []))
        let edited = try XCTUnwrap(ContextSnapshot(
            conversationID: snapshot.conversationID, sessionID: snapshot.sessionID, version: snapshot.version,
            draftVersion: 1, observedAt: now, messages: snapshot.messages, draft: "New draft"
        ))
        XCTAssertFalse(coverage.matches(edited))

        let relocated = snapshot.messages.map { message in
            ContextMessage(id: message.id, speaker: message.speaker, text: message.text, order: message.order,
                           sourceRef: message.sourceRef, bounds: message.bounds.offsetBy(dx: 0.01, dy: 0))
        }
        let differentGeometry = try XCTUnwrap(ContextSnapshot(
            conversationID: snapshot.conversationID, sessionID: snapshot.sessionID, version: snapshot.version,
            draftVersion: snapshot.draftVersion, observedAt: now, messages: relocated, draft: snapshot.draft
        ))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        XCTAssertEqual(try encoder.encode(differentGeometry), try encoder.encode(snapshot))
        XCTAssertFalse(coverage.matches(differentGeometry))

        let duplicated = snapshot.messages.map {
            ContextMessage(id: $0.id, speaker: $0.speaker, text: $0.text, order: 0,
                           sourceRef: $0.sourceRef, bounds: $0.bounds)
        }
        let malformed = try XCTUnwrap(ContextSnapshot(
            conversationID: snapshot.conversationID, sessionID: snapshot.sessionID, version: snapshot.version,
            draftVersion: 0, observedAt: now, messages: duplicated, draft: ""
        ))
        XCTAssertNil(ContextCoverage(snapshot: malformed, sourceMode: .snapshot, certainties: certainty, gaps: [valid]))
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

    func testImportedImageUsesLocalOCRAndRejectsUnreadableBytes() throws {
        let image = try SyntheticFrame.render(lines: [.init("Synthetic import", speaker: .other, y: 510)])
        let data = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(writer, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        let draft = try ContextParser.scanImportedImage(data as Data, frameID: frameID)
        XCTAssertEqual(draft.messages.map(\.text), ["Synthetic import"])
        XCTAssertEqual(draft.messages.map(\.speaker), [.unknown])
        XCTAssertThrowsError(try ContextParser.scanImportedImage(Data("synthetic invalid file".utf8), frameID: frameID))
        XCTAssertThrowsError(try ContextParser.scanImportedImage(Data(count: 12_000_001), frameID: frameID))
    }

    func testDarkLargeSyntheticImportKeepsLinesAndUnknownSpeaker() throws {
        let image = try SyntheticFrame.render(lines: [
            .init("明天下午見", speaker: .other, y: 650),
            .init("Confirmed at three", speaker: .me, y: 350),
        ], typeface: "PingFangTC-Regular", size: 58, dark: true)
        let data = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(writer, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        let draft = try ContextParser.scanImportedImage(data as Data, frameID: frameID)
        XCTAssertEqual(draft.messages.map(\.text), ["明天下午見", "Confirmed at three"])
        XCTAssertEqual(draft.messages.map(\.speaker), [.unknown, .unknown])
    }

    func testImportedImageRegionRestrictsVisionAndKeepsFullFrameCoordinates() throws {
        let image = try SyntheticFrame.render(lines: [
            .init("Top message", speaker: .other, y: 750),
            .init("Bottom message", speaker: .me, y: 240),
        ])
        let data = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(writer, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        let bytes = data as Data
        let full = try ContextParser.scanImportedImage(bytes, frameID: frameID)
        let top = try ContextParser.scanImportedImage(bytes, region: .topHalf, frameID: frameID)
        let bottom = try ContextParser.scanImportedImage(bytes, region: .bottomHalf, frameID: frameID)

        XCTAssertEqual(full.messages.map(\.text), ["Top message", "Bottom message"])
        XCTAssertEqual(top.messages.map(\.text), ["Top message"])
        XCTAssertEqual(bottom.messages.map(\.text), ["Bottom message"])
        let topLine = try XCTUnwrap(top.messages.first)
        let bottomLine = try XCTUnwrap(bottom.messages.first)
        XCTAssertGreaterThan(topLine.bounds.minY, 0.5)
        XCTAssertLessThan(bottomLine.bounds.maxY, 0.5)
        XCTAssertEqual(bottomLine.speaker, .unknown)
    }

    func testCustomImportRectangleKeepsOnlyTheSelectedBilingualScreenshotRegion() throws {
        let image = try SyntheticFrame.render(lines: [
            .init("左上合成文字", speaker: .other, y: 730),
            .init("Upper right", speaker: .me, y: 730),
            .init("Lower left", speaker: .other, y: 240),
        ], typeface: "PingFangTC-Regular", size: 58, dark: true)
        let bytes = try SyntheticFrame.png(image)
        let area = try XCTUnwrap(ContextParser.ImportRectangle(left: 0, top: 15, right: 48, bottom: 55))
        let frame = try ContextParser.prepareImportedImage(bytes, region: .rectangle(area))
        XCTAssertEqual(frame.identity.region, CGRect(x: 0, y: 150, width: 480, height: 400))
        let result = try ContextParser.scanImportedImage(bytes, region: .rectangle(area), frameID: frameID)
        XCTAssertEqual(result.messages.map(\.text), ["左上合成文字"])
        let line = try XCTUnwrap(result.messages.first)
        XCTAssertEqual(line.speaker, .unknown)
        XCTAssertGreaterThanOrEqual(line.bounds.minX, 0)
        XCTAssertLessThanOrEqual(line.bounds.maxX, 0.48)
        XCTAssertGreaterThanOrEqual(line.bounds.minY, 0.45)
        XCTAssertLessThanOrEqual(line.bounds.maxY, 0.85)
    }

    func testCustomImportRectangleRoundsInwardAndRejectsEmptyPixelRanges() throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 101, height: 103, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 101, height: 103))
        let bytes = try SyntheticFrame.png(XCTUnwrap(context.makeImage()))
        let area = try XCTUnwrap(ContextParser.ImportRectangle(left: 12, top: 17, right: 58, bottom: 62))
        let frame = try ContextParser.prepareImportedImage(bytes, region: .rectangle(area))
        XCTAssertEqual(frame.identity.region, CGRect(x: 13, y: 18, width: 45, height: 45))
        let subPixel = try XCTUnwrap(ContextParser.ImportRectangle(left: 1, top: 0, right: 2, bottom: 100))
        XCTAssertThrowsError(try ContextParser.prepareImportedImage(bytes, region: .rectangle(subPixel)))
        XCTAssertNil(ContextParser.ImportRectangle(left: -1, top: 0, right: 100, bottom: 100))
        XCTAssertNil(ContextParser.ImportRectangle(left: 80, top: 0, right: 10, bottom: 100))
        XCTAssertNil(ContextParser.ImportRectangle(left: 0, top: 50, right: 100, bottom: 50))
        XCTAssertNil(ContextParser.ImportRectangle(left: 0, top: 0, right: 100, bottom: 101))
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

    enum RenderError: Error { case missingImage, invalidEncoding }

    static func png(_ image: CGImage, description: String? = nil) throws -> Data {
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw RenderError.invalidEncoding }
        let properties = description.map {
            [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGDescription: $0]] as CFDictionary
        }
        CGImageDestinationAddImage(writer, image, properties)
        guard CGImageDestinationFinalize(writer) else { throw RenderError.invalidEncoding }
        return data as Data
    }

    static func render(lines: [Line], typeface: String = "Helvetica", size: CGFloat = 39, dark: Bool = false) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: 1000, height: 1000, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw RenderError.missingImage }

        context.setFillColor(dark ? CGColor(gray: 0.08, alpha: 1)
                                  : CGColor(red: 0.94, green: 0.95, blue: 0.96, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1000, height: 1000))
        let font = CTFontCreateWithName(typeface as CFString, size, nil)
        for fixture in lines {
            let attributed = CFAttributedStringCreate(nil, fixture.text as CFString, [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: CGColor(gray: dark ? 0.96 : 0.08, alpha: 1),
            ] as CFDictionary)!
            let text = CTLineCreateWithAttributedString(attributed)
            let width = CTLineGetTypographicBounds(text, nil, nil, nil)
            let x: CGFloat
            switch fixture.speaker {
            case .other: x = 48
            case .me: x = 952 - width
            case .unknown: x = (1000 - width) / 2
            }
            let lightColor = fixture.speaker == .me
                ? CGColor(red: 0.78, green: 0.90, blue: 0.78, alpha: 1)
                : CGColor(gray: 1, alpha: 1)
            context.setFillColor(dark ? CGColor(gray: 0.17, alpha: 1) : lightColor)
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
