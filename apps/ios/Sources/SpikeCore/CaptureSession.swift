import CoreGraphics
import CryptoKit
import Foundation

struct CaptureSession: Sendable {
    enum Failure: Error, Equatable {
        case invalidLease
        case inactive
        case scopeMismatch
        case staleVersion
        case invalidObservation
        case invalidOverlap
        case invalidCorrection
        case capacityExceeded
    }

    struct ConfirmedOverlap {
        enum Direction {
            case older
            case newer
        }

        let expectedVersion: Int
        let count: Int
        let direction: Direction

        func ranges(storedCount: Int, capturedCount: Int) -> (stored: Range<Int>, captured: Range<Int>)? {
            guard count > 0, count <= min(storedCount, capturedCount) else { return nil }
            switch direction {
            case .older: return (0..<count, (capturedCount - count)..<capturedCount)
            case .newer: return ((storedCount - count)..<storedCount, 0..<count)
            }
        }
    }

    struct Source: Equatable, Sendable {
        let messageID: UUID
        let reference: String
        let bounds: CGRect
        let observedAt: Date
    }

    struct Attribution: Equatable, Sendable {
        let groupSender: String?
        let quotedLineID: UUID?

        init(groupSender: String? = nil, quotedLineID: UUID? = nil) {
            self.groupSender = groupSender
            self.quotedLineID = quotedLineID
        }
    }

    struct Line: Equatable, Identifiable, Sendable {
        let id: UUID
        fileprivate(set) var text: String
        fileprivate(set) var speaker: ContextSpeaker
        fileprivate(set) var certainty: ContextCoverage.Certainty
        fileprivate(set) var sources: [Source]
        fileprivate(set) var attribution = Attribution()

        fileprivate init(_ message: ContextMessage, observedAt: Date, certainty: ContextCoverage.Certainty) {
            id = message.id
            text = message.text
            speaker = message.speaker
            self.certainty = certainty
            sources = [Source(
                messageID: message.id, reference: message.sourceRef, bounds: message.bounds, observedAt: observedAt
            )]
        }
    }

    struct Segment: Equatable, Identifiable, Sendable {
        let id = UUID()
        fileprivate(set) var lines: [Line]
        fileprivate(set) var observedAt: Date
        fileprivate(set) var gaps: [ContextCoverage.Gap]
    }

    struct View: Equatable {
        let version: Int
        let segments: [Segment]
    }

    static let maximumLeaseSeconds: TimeInterval = 300
    private static let maxTextBytes = 32_768
    private static let maxCachedRegions = 2

    let id: UUID
    let conversationID: UUID
    let startedAt: Date
    let expiresAt: Date
    private(set) var version = 0
    private var segments: [Segment]? = []
    private var lastCheckedAt: Date
    private struct ImageRecognition: Sendable {
        let encodedDigest: SHA256.Digest
        let region: ContextParser.ImportRegion
        let identity: ContextParser.ImportedFrame.Identity
        let lines: [RecognizedLine]
    }

    private var recentRecognitions: [ImageRecognition] = []

    init(conversationID: UUID, id: UUID = UUID(), startedAt: Date, expiresAt: Date) throws {
        let duration = expiresAt.timeIntervalSince(startedAt)
        guard (0...Self.maximumLeaseSeconds).contains(duration), duration > 0,
              startedAt.timeIntervalSince1970.isFinite
        else { throw Failure.invalidLease }
        self.id = id
        self.conversationID = conversationID
        self.startedAt = startedAt
        self.expiresAt = expiresAt
        lastCheckedAt = startedAt
    }

    mutating func append(
        _ snapshot: ContextSnapshot, coverage: ContextCoverage? = nil,
        confirming overlap: ConfirmedOverlap? = nil, at now: Date
    ) throws {
        guard var updated = activeSegments(at: now) else { throw Failure.inactive }
        guard snapshot.conversationID == conversationID, snapshot.sessionID == id else {
            throw Failure.scopeMismatch
        }
        guard snapshot.version == version, overlap.map({ $0.expectedVersion == version }) ?? true
        else { throw Failure.staleVersion }
        guard coverage?.matches(snapshot) != false else { throw Failure.invalidObservation }

        guard let observedAt = try? Date.ISO8601FormatStyle().parse(snapshot.observedAt),
              observedAt.timeIntervalSince1970 >= floor(startedAt.timeIntervalSince1970), observedAt <= now,
              updated.last.map({ observedAt >= $0.observedAt }) ?? true
        else { throw Failure.invalidObservation }
        let sources = updated.flatMap(\.lines).flatMap(\.sources)
        guard sources.count + snapshot.messages.count <= ContextSnapshot.maxMessages, version < Int.max
        else { throw Failure.capacityExceeded }

        var usedIDs = Set(sources.map(\.messageID))
        var usedReferences = Set(sources.map(\.reference))
        let certaintyByID = Dictionary(uniqueKeysWithValues: (coverage?.observations ?? []).map {
            ($0.messageID, $0.certainty)
        })
        let lines = try snapshot.messages.enumerated().map { order, message in
            guard message.order == order, Self.validText(message.text),
                  (1...256).contains(message.sourceRef.utf8.count),
                  usedIDs.insert(message.id).inserted, usedReferences.insert(message.sourceRef).inserted
            else { throw Failure.invalidObservation }
            return Line(message, observedAt: observedAt, certainty: certaintyByID[message.id] ?? .unconfirmed)
        }
        let gaps = coverage?.gaps ?? [.before(.outsideSelection), .after(.outsideSelection)]
        if let overlap {
            guard var segment = updated.popLast() else { throw Failure.invalidOverlap }
            try Self.merge(lines, gaps: gaps, into: &segment, confirming: overlap)
            segment.observedAt = observedAt
            updated.append(segment)
        } else {
            updated.append(Segment(lines: lines, observedAt: observedAt, gaps: gaps))
        }
        guard Self.fitsTextBudget(updated) else { throw Failure.capacityExceeded }
        segments = updated
        version += 1
    }

    mutating func view(at now: Date) -> View? {
        activeSegments(at: now).map { View(version: version, segments: $0) }
    }

    mutating func validateRecognition(from worker: CaptureSession, at now: Date) throws {
        guard worker.id == id, worker.conversationID == conversationID else { throw Failure.scopeMismatch }
        guard worker.version == version else { throw Failure.staleVersion }
        if worker.segments == nil || now < worker.lastCheckedAt { revoke() }
        guard activeSegments(at: now) != nil else { throw Failure.inactive }
    }

    mutating func recognizeImportedFrame(
        _ bytes: Data, region: ContextParser.ImportRegion = .wholeImage, frameID: UUID, expectedVersion: Int, at now: Date,
        recognize: (ContextParser.ImportedFrame) throws -> [RecognizedLine] = ContextParser.recognizeImportedImage
    ) throws -> ContextDraft {
        guard activeSegments(at: now) != nil else { throw Failure.inactive }
        guard expectedVersion == version else { throw Failure.staleVersion }
        guard (1...ContextParser.maximumImportBytes).contains(bytes.count) else { throw Failure.invalidObservation }
        try Task.checkCancellation()
        let digest = SHA256.hash(data: bytes)
        let cached = recentRecognitions.first { $0.region == region }
        let identity: ContextParser.ImportedFrame.Identity
        let lines: [RecognizedLine]
        if let cached, cached.encodedDigest == digest {
            identity = cached.identity
            lines = cached.lines
        } else {
            let frame = try ContextParser.prepareImportedImage(bytes, region: region)
            try Task.checkCancellation()
            identity = frame.identity
            lines = try cached.flatMap { $0.identity == identity ? $0.lines : nil } ?? recognize(frame)
        }
        try Task.checkCancellation()
        let draft = try ContextParser.parse(lines: lines, frameID: frameID)
        recentRecognitions.removeAll { $0.region == region }
        if recentRecognitions.count == Self.maxCachedRegions { recentRecognitions.removeFirst() }
        recentRecognitions.append(ImageRecognition(encodedDigest: digest, region: region, identity: identity, lines: lines))
        return draft
    }

    mutating func snapshot(for segmentID: UUID, draft: String, draftVersion: Int, at now: Date) -> ContextSnapshot? {
        guard let segment = activeSegments(at: now)?.first(where: { $0.id == segmentID }) else { return nil }
        return snapshot(of: segment, draft: draft, draftVersion: draftVersion)
    }

    mutating func selection(for segmentID: UUID, draft: String, draftVersion: Int, at now: Date) -> ContextSelection? {
        guard let segment = activeSegments(at: now)?.first(where: { $0.id == segmentID }),
              let snapshot = snapshot(of: segment, draft: draft, draftVersion: draftVersion),
              let coverage = ContextCoverage(
                  snapshot: snapshot, sourceMode: .session,
                  certainties: Dictionary(uniqueKeysWithValues: segment.lines.map { ($0.id, $0.certainty) }),
                  gaps: segment.gaps
              )
        else { return nil }
        return ContextSelection(snapshot: snapshot, coverage: coverage)
    }

    private func snapshot(of segment: Segment, draft: String, draftVersion: Int) -> ContextSnapshot? {
        let messages = segment.lines.enumerated().map { order, line in
            ContextMessage(
                id: line.id, speaker: line.speaker, text: line.text, order: order,
                sourceRef: line.sources[0].reference, bounds: line.sources[0].bounds
            )
        }
        return ContextSnapshot(
            conversationID: conversationID, sessionID: id, version: version, draftVersion: draftVersion,
            observedAt: segment.observedAt, messages: messages, draft: draft
        )
    }

    mutating func correct(
        message id: UUID, text: String, speaker: ContextSpeaker, attribution: Attribution = Attribution(),
        expectedVersion: Int, at now: Date
    ) throws {
        guard var updated = activeSegments(at: now) else { throw Failure.inactive }
        guard expectedVersion == version else { throw Failure.staleVersion }
        guard Self.validText(text), let segment = updated.firstIndex(where: { $0.lines.contains { $0.id == id } }),
              let line = updated[segment].lines.firstIndex(where: { $0.id == id })
        else { throw Failure.invalidCorrection }
        if let groupSender = attribution.groupSender {
            guard speaker == .unknown, (1...80).contains(groupSender.utf8.count),
                  groupSender == groupSender.trimmingCharacters(in: .whitespacesAndNewlines),
                  groupSender.rangeOfCharacter(from: .controlCharacters) == nil,
                  groupSender.rangeOfCharacter(from: .newlines) == nil
            else { throw Failure.invalidCorrection }
        }
        if let quotedID = attribution.quotedLineID {
            guard updated[segment].lines[..<line].contains(where: { $0.id == quotedID })
            else { throw Failure.invalidCorrection }
        }
        updated[segment].lines[line].attribution = attribution
        updated[segment].lines[line].text = text
        updated[segment].lines[line].speaker = speaker
        updated[segment].lines[line].certainty = .confirmed
        guard Self.fitsTextBudget(updated), version < Int.max else { throw Failure.capacityExceeded }
        segments = updated
        version += 1
    }

    mutating func revoke() {
        segments = nil
        recentRecognitions.removeAll()
    }

    private mutating func activeSegments(at now: Date) -> [Segment]? {
        guard now.timeIntervalSinceReferenceDate.isFinite, lastCheckedAt <= now, now < expiresAt else {
            revoke()
            return nil
        }
        lastCheckedAt = now
        return segments
    }

    private static func merge(
        _ incoming: [Line], gaps: [ContextCoverage.Gap], into segment: inout Segment, confirming overlap: ConfirmedOverlap
    ) throws {
        guard let ranges = overlap.ranges(storedCount: segment.lines.count, capturedCount: incoming.count)
        else { throw Failure.invalidOverlap }
        let stitched = try zip(segment.lines[ranges.stored], incoming[ranges.captured]).map { stored, captured in
            guard stored.speaker == captured.speaker, stored.text.utf8.elementsEqual(captured.text.utf8)
            else { throw Failure.invalidOverlap }
            var combined = stored
            combined.sources += captured.sources
            if stored.certainty == .confirmed || captured.certainty == .confirmed {
                combined.certainty = .confirmed
            } else if captured.certainty == .ocrUncertain {
                combined.certainty = .ocrUncertain
            }
            return combined
        }
        let lines: [Line]
        switch overlap.direction {
        case .older:
            lines = Array(incoming[..<ranges.captured.lowerBound]) + stitched + segment.lines[ranges.stored.upperBound...]
        case .newer:
            lines = Array(segment.lines[..<ranges.stored.lowerBound]) + stitched + incoming[ranges.captured.upperBound...]
        }
        let retainedIDs = Dictionary(uniqueKeysWithValues: zip(incoming[ranges.captured], stitched).map { ($0.id, $1.id) })
        let prior = reanchor(segment.gaps, from: segment.lines, to: lines)
        let added = reanchor(gaps, from: incoming, to: lines, retainedIDs: retainedIDs)
        var seen = Set<ContextCoverage.Gap>()
        let combined = (prior + added).filter { seen.insert($0).inserted }
        guard combined.count <= ContextCoverage.maximumGapCount else { throw Failure.capacityExceeded }
        segment.lines = lines
        segment.gaps = combined.isEmpty ? [.unknown(.unobserved)] : combined
    }

    private static func reanchor(
        _ gaps: [ContextCoverage.Gap], from original: [Line], to combined: [Line], retainedIDs: [UUID: UUID] = [:]
    ) -> [ContextCoverage.Gap] {
        let first = original.first.map { retainedIDs[$0.id] ?? $0.id }
        let last = original.last.map { retainedIDs[$0.id] ?? $0.id }
        return gaps.compactMap { gap in
            switch gap {
            case let .between(after, before, reason):
                .between(after: retainedIDs[after] ?? after, before: retainedIDs[before] ?? before, reason: reason)
            case let .before(reason) where first != combined.first?.id,
                 let .after(reason) where last != combined.last?.id:
                reason == .outsideSelection ? nil : .unknown(reason)
            default:
                gap
            }
        }
    }

    private static func validText(_ text: String) -> Bool {
        text.utf8.count <= 2_048 && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func fitsTextBudget(_ segments: [Segment]) -> Bool {
        segments.flatMap(\.lines).reduce(0) { total, line in
            total + line.text.utf8.count + (line.attribution.groupSender?.utf8.count ?? 0)
        } <= maxTextBytes
    }
}
