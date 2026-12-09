import CoreGraphics
import Foundation
import Vision

enum ContextSpeaker: String, Encodable {
    case me = "self"
    case other
    case unknown
}

enum SpeakerLayout {
    case unknown
    case otherOnLeft
}

enum ContextParserError: Error {
    case invalidFrame
    case recognitionFailed
    case invalidObservation
    case invalidCorrection
    case invalidSnapshot
}

struct ContextMessage: Encodable {
    let id: UUID
    let speaker: ContextSpeaker
    let text: String
    let order: Int
    let sourceRef: String
    let bounds: CGRect

    private enum CodingKeys: String, CodingKey {
        case id, speaker, text, order
        case sourceRef = "source_ref"
    }
}

struct ContextSnapshot: Encodable {
    let conversationID: UUID
    let sessionID: UUID
    let version: Int
    let draftVersion: Int
    let observedAt: String
    let messages: [ContextMessage]
    let draft: String
    let historyComplete = false
    let recipientVerified = false

    fileprivate init(
        conversationID: UUID, sessionID: UUID, version: Int, draftVersion: Int,
        observedAt: String, messages: [ContextMessage], draft: String
    ) {
        self.conversationID = conversationID
        self.sessionID = sessionID
        self.version = version
        self.draftVersion = draftVersion
        self.observedAt = observedAt
        self.messages = messages
        self.draft = draft
    }

    private enum CodingKeys: String, CodingKey {
        case conversationID = "conversation_id"
        case sessionID = "session_id"
        case version, messages, draft
        case draftVersion = "draft_version"
        case observedAt = "observed_at"
        case historyComplete = "history_complete"
        case recipientVerified = "recipient_verified"
    }
}

struct ContextDraft {
    private(set) var messages: [ContextMessage]

    fileprivate init(messages: [ContextMessage]) {
        self.messages = messages
    }

    mutating func correct(message id: UUID, text: String, speaker: ContextSpeaker) throws {
        guard ContextParser.validText(text),
              let index = messages.firstIndex(where: { $0.id == id })
        else { throw ContextParserError.invalidCorrection }
        let original = messages[index]
        messages[index] = ContextMessage(
            id: id, speaker: speaker, text: text, order: original.order,
            sourceRef: original.sourceRef, bounds: original.bounds
        )
    }

    func confirm(
        conversationID: UUID, sessionID: UUID, version: Int, draftVersion: Int,
        observedAt: Date, draft: String
    ) throws -> ContextSnapshot {
        guard version >= 0, draftVersion >= 0,
              draft.unicodeScalars.count <= 8_000,
              (-62_135_596_800.0..<253_402_300_800.0).contains(observedAt.timeIntervalSince1970),
              !messages.isEmpty,
              messages.reduce(0, { $0 + $1.text.utf8.count }) <= 32_768
        else { throw ContextParserError.invalidSnapshot }
        let timestamp = observedAt.ISO8601Format()
        guard timestamp.utf8.count == 20, !timestamp.hasPrefix("0000")
        else { throw ContextParserError.invalidSnapshot }
        return ContextSnapshot(
            conversationID: conversationID, sessionID: sessionID, version: version,
            draftVersion: draftVersion, observedAt: timestamp, messages: messages, draft: draft
        )
    }
}

struct RecognizedLine {
    let text: String
    let bounds: CGRect
    let confidence: Float
}

enum ContextParser {
    static let recognitionRevision = VNRecognizeTextRequestRevision3
    static let recognitionLanguages = ["zh-Hant", "en-US"]
    private static let unitBounds = CGRect(x: 0, y: 0, width: 1, height: 1)
    private static let maxLines = 200

    static func scan(
        image: CGImage, region: CGRect, frameID: UUID, layout: SpeakerLayout = .unknown
    ) throws -> ContextDraft {
        let imageBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard image.width <= 8_192, image.height <= 8_192,
              image.width * image.height <= 12_000_000,
              validBounds(region, inside: imageBounds), region == region.integral,
              let cropped = image.cropping(to: region)
        else { throw ContextParserError.invalidFrame }

        let request = VNRecognizeTextRequest()
        request.revision = recognitionRevision
        request.recognitionLevel = .accurate
        request.recognitionLanguages = recognitionLanguages
        request.usesLanguageCorrection = false
        do {
            try VNImageRequestHandler(cgImage: cropped, orientation: .up).perform([request])
        } catch {
            throw ContextParserError.recognitionFailed
        }
        let observations = request.results ?? []
        guard observations.count <= maxLines else { throw ContextParserError.invalidObservation }
        let lines = observations.compactMap { observation -> RecognizedLine? in
            guard let best = observation.topCandidates(1).first else { return nil }
            let bounds = observation.boundingBox
            let fullImageBounds = CGRect(
                x: (region.minX + bounds.minX * region.width) / imageBounds.width,
                y: (imageBounds.height - region.maxY + bounds.minY * region.height) / imageBounds.height,
                width: bounds.width * region.width / imageBounds.width,
                height: bounds.height * region.height / imageBounds.height
            )
            return RecognizedLine(text: best.string, bounds: fullImageBounds, confidence: best.confidence)
        }
        return try parse(lines: lines, frameID: frameID, layout: layout)
    }

    static func parse(
        lines: [RecognizedLine], frameID: UUID, layout: SpeakerLayout = .unknown
    ) throws -> ContextDraft {
        guard lines.count <= maxLines,
              lines.allSatisfy({ validText($0.text) && validBounds($0.bounds, inside: unitBounds)
                  && (0...1).contains($0.confidence) })
        else { throw ContextParserError.invalidObservation }

        let ordered = lines.enumerated().sorted { first, second in
            let lhs = first.element.bounds
            let rhs = second.element.bounds
            if lhs.maxY != rhs.maxY { return lhs.maxY > rhs.maxY }
            if lhs.minX != rhs.minX { return lhs.minX < rhs.minX }
            return first.offset < second.offset
        }
        let candidates = ordered.enumerated().map { order, item in
            let line = item.element
            return ContextMessage(
                id: UUID(), speaker: classify(line, layout: layout), text: line.text,
                order: order, sourceRef: "\(frameID.uuidString)#\(order)", bounds: line.bounds
            )
        }
        return ContextDraft(messages: candidates)
    }

    fileprivate static func validText(_ text: String) -> Bool {
        text.utf8.count <= 2_048 && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func validBounds(_ bounds: CGRect, inside enclosing: CGRect) -> Bool {
        bounds.origin.x.isFinite && bounds.origin.y.isFinite
            && bounds.size.width.isFinite && bounds.size.height.isFinite
            && bounds.size.width > 0 && bounds.size.height > 0 && enclosing.contains(bounds)
    }

    private static func classify(_ line: RecognizedLine, layout: SpeakerLayout) -> ContextSpeaker {
        guard layout == .otherOnLeft, line.confidence >= 0.5 else { return .unknown }
        let bounds = line.bounds
        if bounds.minX <= 0.17 && bounds.maxX <= 0.48 { return .other }
        if bounds.maxX >= 0.83 && bounds.minX >= 0.52 { return .me }
        return .unknown
    }
}
