import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

enum SpeakerLayout {
    case unknown
    case otherOnLeft
}

enum ContextParserError: Error {
    case invalidFrame
    case emptyRegion
    case recognitionFailed
    case invalidObservation
    case invalidCorrection
    case invalidSnapshot
}

struct ContextDraft: Sendable {
    private(set) var messages: [ContextMessage]
    private var certainties: [UUID: ContextCoverage.Certainty]

    fileprivate init(messages: [ContextMessage], certainties: [UUID: ContextCoverage.Certainty]) {
        self.messages = messages
        self.certainties = certainties
    }

    var screenshotFrame: ScreenshotTranscript.Frame {
        var sections: [[ScreenshotTranscript.Line]] = []
        var previous: CGRect?
        for message in messages {
            let bounds = message.bounds
            let uncertain = certainties[message.id] == .ocrUncertain
            let side = uncertain ? .unknown : ContextParser.screenshotSide(bounds)
            let line = ScreenshotTranscript.Line(text: message.text, side: side, uncertain: uncertain)
            if let previous, let section = sections.indices.last,
               !Self.isVisuallySeparated(previous, bounds) {
                sections[section].append(line)
            } else {
                sections.append([line])
            }
            previous = bounds
        }
        return ScreenshotTranscript.Frame(sections: sections)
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
        certainties[id] = .confirmed
    }

    func confirm(
        conversationID: UUID, sessionID: UUID, version: Int, draftVersion: Int,
        observedAt: Date, draft: String
    ) throws -> ContextSnapshot {
        guard let snapshot = ContextSnapshot(
            conversationID: conversationID, sessionID: sessionID, version: version,
            draftVersion: draftVersion, observedAt: observedAt, messages: messages, draft: draft
        )
        else { throw ContextParserError.invalidSnapshot }
        return snapshot
    }

    func confirmWithCoverage(
        conversationID: UUID, sessionID: UUID, version: Int, draftVersion: Int,
        observedAt: Date, draft: String
    ) throws -> ContextSelection {
        let snapshot = try confirm(
            conversationID: conversationID, sessionID: sessionID, version: version,
            draftVersion: draftVersion, observedAt: observedAt, draft: draft
        )
        let gaps = zip(messages, messages.dropFirst()).compactMap { earlier, later -> ContextCoverage.Gap? in
            guard Self.isVisuallySeparated(earlier.bounds, later.bounds) else { return nil }
            return .between(after: earlier.id, before: later.id, reason: .uncertainAlignment)
        }
        guard let coverage = ContextCoverage(
            snapshot: snapshot, sourceMode: .snapshot, certainties: certainties,
            gaps: [.before(.outsideSelection)] + gaps + [.after(.outsideSelection)]
        ) else { throw ContextParserError.invalidSnapshot }
        return ContextSelection(snapshot: snapshot, coverage: coverage)
    }

    private static func isVisuallySeparated(_ earlier: CGRect, _ later: CGRect) -> Bool {
        earlier.minY - later.maxY > max(0.12, 3 * max(earlier.height, later.height))
    }
}

struct ScreenshotTranscript: Sendable {
    enum Side: Sendable {
        case left
        case right
        case unknown
    }

    struct Line: Sendable {
        let text: String
        let side: Side
        let uncertain: Bool
    }

    struct Frame: Sendable {
        fileprivate let sections: [[Line]]
        var isEmpty: Bool { sections.isEmpty }
    }

    struct Source: Sendable {
        let screenshot: Int
        let screenshotCount: Int
        let section: Int
        let sectionCount: Int
        let uncertainLineCount: Int
    }

    struct Section: Sendable {
        let lines: [Line]
        let source: Source
    }

    let sections: [Section]

    init(frames: [Frame]) {
        sections = frames.enumerated().flatMap { frameIndex, frame in
            frame.sections.enumerated().map { sectionIndex, lines in
                Section(lines: lines, source: Source(
                    screenshot: frameIndex + 1, screenshotCount: frames.count,
                    section: sectionIndex + 1, sectionCount: frame.sections.count,
                    uncertainLineCount: lines.filter(\.uncertain).count
                ))
            }
        }
    }

    func section(at index: Int) -> Section? {
        sections.indices.contains(index) ? sections[index] : nil
    }

    func hasTwoSides(for index: Int) -> Bool {
        guard let lines = section(at: index)?.lines else { return false }
        return lines.contains { $0.side == .left } && lines.contains { $0.side == .right }
    }

    func text(for index: Int, rightIsMe: Bool = false) -> String? {
        guard let lines = section(at: index)?.lines else { return nil }
        if lines.count == 1 { return lines[0].text }
        return lines.map { line in
            let label = switch line.side {
            case .left: rightIsMe ? "對方" : "左側"
            case .right: rightIsMe ? "我" : "右側"
            case .unknown: "未確認"
            }
            return "\(label)：\(line.text)"
        }.joined(separator: "\n")
    }
}

struct RecognizedLine: Sendable {
    let text: String
    let bounds: CGRect
    let confidence: Float
}

enum ContextParser {
    enum ImportRegion: Hashable, Sendable {
        case wholeImage
        case topHalf
        case bottomHalf
        case rectangle(ImportRectangle)
    }

    struct ImportRectangle: Hashable, Sendable {
        let left: Int
        let top: Int
        let right: Int
        let bottom: Int

        init?(left: Int, top: Int, right: Int, bottom: Int) {
            guard left >= 0, left < right, right <= 100,
                  top >= 0, top < bottom, bottom <= 100 else { return nil }
            self.left = left
            self.top = top
            self.right = right
            self.bottom = bottom
        }

        fileprivate func pixelBounds(width: Int, height: Int) throws -> CGRect {
            let minX = (width * left + 99) / 100
            let minY = (height * top + 99) / 100
            let maxX = width * right / 100
            let maxY = height * bottom / 100
            guard minX < maxX, minY < maxY else { throw ContextParserError.emptyRegion }
            return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }
    }

    struct ImportedFrame {
        struct Identity: Equatable, Sendable {
            let frameSize: CGSize
            let region: CGRect
            let pixels: SHA256.Digest
        }

        let identity: Identity
        fileprivate let croppedImage: CGImage
    }

    static let recognitionRevision = VNRecognizeTextRequestRevision3
    static let recognitionLanguages = ["zh-Hant", "en-US"]
    static let maximumImportBytes = 12_000_000
    private static let unitBounds = CGRect(x: 0, y: 0, width: 1, height: 1)
    private static let minimumConfidence: Float = 0.5
    private static let importedImageTypes = Set([UTType.png.identifier, UTType.jpeg.identifier, UTType.heic.identifier])

    static func scanImportedImage(
        _ data: Data, region: ImportRegion = .wholeImage, frameID: UUID, layout: SpeakerLayout = .unknown
    ) throws -> ContextDraft {
        let frame = try prepareImportedImage(data, region: region)
        return try parse(lines: recognizeImportedImage(frame), frameID: frameID, layout: layout)
    }

    static func prepareImportedImage(_ data: Data, region: ImportRegion) throws -> ImportedFrame {
        guard (1...maximumImportBytes).contains(data.count),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) == 1,
              let type = CGImageSourceGetType(source), importedImageTypes.contains(type as String),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              validFrameSize(width: width, height: height),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: max(width, height),
                  kCGImageSourceShouldCache: false,
              ] as CFDictionary)
        else { throw ContextParserError.invalidFrame }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let halves = bounds.divided(atDistance: CGFloat(image.height / 2), from: .minYEdge)
        let crop = switch region {
        case .wholeImage: bounds
        case .topHalf: halves.slice
        case .bottomHalf: halves.remainder
        case .rectangle(let selection): try selection.pixelBounds(width: image.width, height: image.height)
        }
        let cropped = try croppedImage(image, to: crop)
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(
                  data: nil, width: cropped.width, height: cropped.height, bitsPerComponent: 8,
                  bytesPerRow: cropped.width * 4, space: colorSpace, bitmapInfo: bitmapInfo
              ),
              let pixels = bitmap.data
        else { throw ContextParserError.invalidFrame }
        bitmap.setBlendMode(.copy)
        bitmap.draw(cropped, in: CGRect(origin: .zero, size: crop.size))
        var hash = SHA256()
        hash.update(bufferPointer: UnsafeRawBufferPointer(start: pixels, count: bitmap.bytesPerRow * bitmap.height))
        guard let normalized = bitmap.makeImage() else { throw ContextParserError.invalidFrame }
        return ImportedFrame(
            identity: .init(frameSize: bounds.size, region: crop, pixels: hash.finalize()), croppedImage: normalized
        )
    }

    static func recognizeImportedImage(_ frame: ImportedFrame) throws -> [RecognizedLine] {
        try recognize(cropped: frame.croppedImage, region: frame.identity.region, frameSize: frame.identity.frameSize)
    }

    static func scan(
        image: CGImage, region: CGRect, frameID: UUID, layout: SpeakerLayout = .unknown
    ) throws -> ContextDraft {
        let cropped = try croppedImage(image, to: region)
        let frameSize = CGSize(width: image.width, height: image.height)
        return try parse(
            lines: recognize(cropped: cropped, region: region, frameSize: frameSize), frameID: frameID, layout: layout
        )
    }

    private static func croppedImage(_ image: CGImage, to region: CGRect) throws -> CGImage {
        let imageBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard validFrameSize(width: image.width, height: image.height),
              validBounds(region, inside: imageBounds), region == region.integral,
              let cropped = image.cropping(to: region)
        else { throw ContextParserError.invalidFrame }
        return cropped
    }

    private static func recognize(cropped: CGImage, region: CGRect, frameSize: CGSize) throws -> [RecognizedLine] {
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
        guard observations.count <= ContextSnapshot.maxMessages else { throw ContextParserError.invalidObservation }
        return observations.compactMap { observation -> RecognizedLine? in
            guard let best = observation.topCandidates(1).first else { return nil }
            let bounds = observation.boundingBox
            let fullImageBounds = CGRect(
                x: (region.minX + bounds.minX * region.width) / frameSize.width,
                y: (frameSize.height - region.maxY + bounds.minY * region.height) / frameSize.height,
                width: bounds.width * region.width / frameSize.width,
                height: bounds.height * region.height / frameSize.height
            )
            return RecognizedLine(text: best.string, bounds: fullImageBounds, confidence: best.confidence)
        }
    }

    static func parse(
        lines: [RecognizedLine], frameID: UUID, layout: SpeakerLayout = .unknown
    ) throws -> ContextDraft {
        guard lines.count <= ContextSnapshot.maxMessages,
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
        let candidates = ordered.enumerated().map { order, item -> (ContextMessage, ContextCoverage.Certainty) in
            let line = item.element
            let message = ContextMessage(
                id: UUID(), speaker: classify(line, layout: layout), text: line.text,
                order: order, sourceRef: "\(frameID.uuidString)#\(order)", bounds: line.bounds
            )
            return (message, line.confidence >= minimumConfidence ? .unconfirmed : .ocrUncertain)
        }
        return ContextDraft(
            messages: candidates.map(\.0),
            certainties: Dictionary(uniqueKeysWithValues: candidates.map { message, certainty in (message.id, certainty) })
        )
    }

    fileprivate static func validText(_ text: String) -> Bool {
        text.utf8.count <= 2_048 && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func validFrameSize(width: Int, height: Int) -> Bool {
        (1...8_192).contains(width) && (1...8_192).contains(height) && width * height <= 12_000_000
    }

    private static func validBounds(_ bounds: CGRect, inside enclosing: CGRect) -> Bool {
        bounds.origin.x.isFinite && bounds.origin.y.isFinite
            && bounds.size.width.isFinite && bounds.size.height.isFinite
            && bounds.size.width > 0 && bounds.size.height > 0 && enclosing.contains(bounds)
    }

    private static func classify(_ line: RecognizedLine, layout: SpeakerLayout) -> ContextSpeaker {
        guard layout == .otherOnLeft, line.confidence >= minimumConfidence else { return .unknown }
        switch screenshotSide(line.bounds) {
        case .left: return .other
        case .right: return .me
        case .unknown: return .unknown
        }
    }

    fileprivate static func screenshotSide(_ bounds: CGRect) -> ScreenshotTranscript.Side {
        if bounds.minX <= 0.17 && bounds.maxX <= 0.48 { return .left }
        if bounds.maxX >= 0.83 && bounds.minX >= 0.52 { return .right }
        return .unknown
    }
}
