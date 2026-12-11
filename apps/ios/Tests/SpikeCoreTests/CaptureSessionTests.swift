import CoreGraphics
import Foundation
import XCTest
@testable import SpikeCore

final class CaptureSessionTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000.5)

    func testMatchingTextWithoutConfirmationStaysInSeparateSegments() throws {
        var session = try makeSession()
        try session.append(try frame(["明天見", "好"], in: session), at: start)
        try session.append(try frame(["好", "下午三點"], in: session), at: start)

        let view = try XCTUnwrap(session.view(at: start))
        XCTAssertEqual(view.segments.map { $0.lines.map(\.text) }, [["明天見", "好"], ["好", "下午三點"]])
        let selected = try XCTUnwrap(session.snapshot(
            for: view.segments[1].id, draft: "", draftVersion: 2, at: start
        ))
        XCTAssertEqual(selected.messages.map(\.text), ["好", "下午三點"])
        XCTAssertEqual(selected.conversationID, session.conversationID)
        XCTAssertEqual(selected.sessionID, session.id)
        XCTAssertEqual(selected.version, view.version)
        XCTAssertEqual(selected.draftVersion, 2)
        XCTAssertTrue(selected.messages.allSatisfy { $0.speaker == .unknown })
        XCTAssertFalse(selected.recipientVerified)
        XCTAssertFalse(selected.historyComplete)
    }

    func testConfirmedContiguousOverlapPreservesRepeatedOccurrencesAndBothSources() throws {
        var session = try makeSession()
        let first = try frame(["Start", "收到", "收到"], in: session)
        try session.append(first, at: start)
        let second = try frame(["收到", "收到", "Done"], in: session)
        try session.append(second, confirming: .init(expectedVersion: session.version, count: 2, direction: .newer), at: start)

        let view = try XCTUnwrap(session.view(at: start))
        XCTAssertEqual(view.segments.count, 1)
        let lines = view.segments[0].lines
        XCTAssertEqual(lines.map(\.text), ["Start", "收到", "收到", "Done"])
        XCTAssertNotEqual(lines[1].id, lines[2].id)
        XCTAssertEqual(lines[1].sources.map(\.reference), [first.messages[1].sourceRef, second.messages[0].sourceRef])
        XCTAssertEqual(lines[2].sources.map(\.reference), [first.messages[2].sourceRef, second.messages[1].sourceRef])

        let selected = try XCTUnwrap(session.snapshot(for: view.segments[0].id, draft: "", draftVersion: 0, at: start))
        XCTAssertEqual(selected.messages.map(\.order), [0, 1, 2, 3])
    }

    func testEarlierFramePrependsAndInvalidAlignmentDoesNotChangeCollection() throws {
        var session = try makeSession()
        try session.append(try frame(["Together", "Later"], in: session), at: start)
        let before = try XCTUnwrap(session.view(at: start))
        let earlier = try frame(["Earlier", "Together"], in: session)
        XCTAssertThrowsError(try session.append(
            earlier, confirming: .init(expectedVersion: session.version, count: 2, direction: .older), at: start
        )) { XCTAssertEqual($0 as? CaptureSession.Failure, .invalidOverlap) }
        let otherSpeaker = try frame(["Earlier", "Together"], in: session, layout: .otherOnLeft)
        XCTAssertThrowsError(try session.append(
            otherSpeaker, confirming: .init(expectedVersion: session.version, count: 1, direction: .older), at: start
        )) { XCTAssertEqual($0 as? CaptureSession.Failure, .invalidOverlap) }
        XCTAssertEqual(session.view(at: start), before)

        try session.append(earlier, confirming: .init(expectedVersion: session.version, count: 1, direction: .older), at: start)
        let after = try XCTUnwrap(session.view(at: start))
        XCTAssertEqual(after.segments[0].id, before.segments[0].id)
        XCTAssertEqual(after.segments[0].lines.map(\.text), ["Earlier", "Together", "Later"])
    }

    func testScopeStaleVersionAndRepeatedFrameRejectWithoutMutation() throws {
        var session = try makeSession()
        let originalFrameID = UUID()
        let original = try frame(["Selected"], in: session, frameID: originalFrameID)
        try session.append(original, at: start)
        let before = try XCTUnwrap(session.view(at: start))
        let otherContact = try frame(["Other"], in: session, conversationID: UUID())
        let otherSession = try frame(["Other"], in: session, sessionID: UUID())
        for invalid in [otherContact, otherSession] {
            XCTAssertThrowsError(try session.append(invalid, at: start)) {
                XCTAssertEqual($0 as? CaptureSession.Failure, .scopeMismatch)
            }
        }
        XCTAssertThrowsError(try session.append(original, at: start)) {
            XCTAssertEqual($0 as? CaptureSession.Failure, .staleVersion)
        }
        XCTAssertThrowsError(try session.append(
            try frame(["Selected"], in: session, frameID: originalFrameID), at: start
        )) { XCTAssertEqual($0 as? CaptureSession.Failure, .invalidObservation) }
        let next = try frame(["Selected", "Next"], in: session)
        XCTAssertThrowsError(try session.append(
            next, confirming: .init(expectedVersion: 0, count: 1, direction: .newer), at: start
        )) { XCTAssertEqual($0 as? CaptureSession.Failure, .staleVersion) }
        XCTAssertEqual(session.view(at: start), before)
    }

    func testCorrectionInvalidatesPriorVersionAndPreservesProvenance() throws {
        var session = try makeSession()
        try session.append(try frame(["Wrong"], in: session), at: start)
        let before = try XCTUnwrap(session.view(at: start))
        let line = before.segments[0].lines[0]
        let selectionID = before.segments[0].id
        let oldSnapshot = try XCTUnwrap(session.snapshot(for: selectionID, draft: "", draftVersion: 0, at: start))
        let pendingFrame = try frame(["Next"], in: session)

        try session.correct(message: line.id, text: "Corrected", speaker: .other, expectedVersion: before.version, at: start)
        let after = try XCTUnwrap(session.view(at: start))
        let corrected = try XCTUnwrap(session.snapshot(for: selectionID, draft: "", draftVersion: 0, at: start))
        XCTAssertGreaterThan(corrected.version, oldSnapshot.version)
        XCTAssertEqual(corrected.messages.first?.text, "Corrected")
        XCTAssertEqual(corrected.messages.first?.speaker, .other)
        XCTAssertEqual(after.segments[0].lines[0].sources, line.sources)
        XCTAssertThrowsError(try session.append(pendingFrame, at: start)) {
            XCTAssertEqual($0 as? CaptureSession.Failure, .staleVersion)
        }
        XCTAssertThrowsError(try session.correct(
            message: line.id, text: " ", speaker: .unknown, expectedVersion: after.version, at: start
        )) { XCTAssertEqual($0 as? CaptureSession.Failure, .invalidCorrection) }
        XCTAssertEqual(session.view(at: start), after)
    }

    func testExpirationAndRevocationPurgeEvenAfterClockRollback() throws {
        var expired = try makeSession()
        try expired.append(try frame(["Test only"], in: expired), at: start)
        let segmentID = try XCTUnwrap(expired.view(at: start)).segments[0].id
        XCTAssertNil(expired.snapshot(
            for: segmentID, draft: "", draftVersion: 0, at: start.addingTimeInterval(300)
        ))
        XCTAssertNil(expired.view(at: start))
        XCTAssertThrowsError(try expired.append(try frame(["Late"], in: expired), at: start)) {
            XCTAssertEqual($0 as? CaptureSession.Failure, .inactive)
        }

        var revoked = try makeSession()
        try revoked.append(try frame(["Test only"], in: revoked), at: start)
        revoked.revoke()
        revoked.revoke()
        XCTAssertNil(revoked.view(at: start))
    }

    func testExplicitAttributionLinksOneExactOccurrenceAndStaysLocal() throws {
        var session = try makeSession()
        try session.append(try frame(["收到", "收到", "我來跟進"], in: session), at: start)
        let before = try XCTUnwrap(session.view(at: start))
        let lines = before.segments[0].lines
        XCTAssertTrue(lines.allSatisfy { $0.speaker == .unknown })
        XCTAssertTrue(lines.allSatisfy { $0.attribution == .init() })

        try session.correct(message: lines[2].id, text: lines[2].text, speaker: .unknown,
                            attribution: .init(groupSender: "合成成員", quotedLineID: lines[1].id),
                            expectedVersion: before.version, at: start)
        let after = try XCTUnwrap(session.view(at: start))
        let reply = after.segments[0].lines[2]
        XCTAssertEqual(after.version, before.version + 1)
        XCTAssertEqual(reply.attribution.groupSender, "合成成員")
        XCTAssertEqual(reply.speaker, .unknown)
        XCTAssertEqual(reply.attribution.quotedLineID, lines[1].id)
        XCTAssertNotEqual(reply.attribution.quotedLineID, lines[0].id)
        XCTAssertEqual(reply.sources, lines[2].sources)
        XCTAssertTrue(after.segments[0].lines.prefix(2).allSatisfy { $0.speaker == .unknown })

        try session.append(
            try frame(["早安", "收到"], in: session),
            confirming: .init(expectedVersion: after.version, count: 1, direction: .older), at: start
        )
        let stitched = try XCTUnwrap(session.view(at: start))
        XCTAssertEqual(stitched.segments[0].lines.map(\.id).dropFirst(), lines.map(\.id)[...])
        XCTAssertEqual(stitched.segments[0].lines[3].attribution.quotedLineID, lines[1].id)

        let snapshot = try XCTUnwrap(session.snapshot(for: before.segments[0].id, draft: "", draftVersion: 0, at: start))
        XCTAssertFalse(snapshot.recipientVerified)
        XCTAssertFalse(snapshot.historyComplete)
        XCTAssertEqual(snapshot.messages[3].speaker, .unknown)
        let wire = try JSONEncoder().encode(snapshot)
        XCTAssertFalse(String(decoding: wire, as: UTF8.self).contains("合成成員"))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: wire) as? [String: Any])
        let messages = try XCTUnwrap(payload["messages"] as? [[String: Any]])
        XCTAssertEqual(Set(messages[3].keys), ["id", "speaker", "text", "order", "source_ref"])

        try session.correct(message: reply.id, text: reply.text, speaker: .unknown,
                            attribution: .init(), expectedVersion: stitched.version, at: start)
        XCTAssertEqual(session.view(at: start)?.segments[0].lines[3].attribution, .init())
        session.revoke()
        XCTAssertNil(session.view(at: start))
    }

    func testAttributionRejectsCrossSegmentForwardDirectSenderAndStaleEditsAtomically() throws {
        var session = try makeSession()
        try session.append(try frame(["Different segment"], in: session), at: start)
        try session.append(try frame(["Earlier", "Reply", "Later"], in: session), at: start)
        let before = try XCTUnwrap(session.view(at: start))
        let lines = before.segments[1].lines
        for target in [before.segments[0].lines[0].id, lines[1].id, lines[2].id, UUID()] {
            XCTAssertThrowsError(try session.correct(
                message: lines[1].id, text: "Edited", speaker: .other, attribution: .init(quotedLineID: target),
                expectedVersion: before.version, at: start
            )) { XCTAssertEqual($0 as? CaptureSession.Failure, .invalidCorrection) }
        }
        for label in [" ", "Synthetic\nlabel", String(repeating: "測", count: 30)] {
            XCTAssertThrowsError(try session.correct(
                message: lines[1].id, text: "Edited", speaker: .unknown, attribution: .init(groupSender: label),
                expectedVersion: before.version, at: start
            )) { XCTAssertEqual($0 as? CaptureSession.Failure, .invalidCorrection) }
        }
        for directSender: ContextSpeaker in [.me, .other] {
            XCTAssertThrowsError(try session.correct(
                message: lines[1].id, text: "Edited", speaker: directSender,
                attribution: .init(groupSender: "Synthetic label"), expectedVersion: before.version, at: start
            )) { XCTAssertEqual($0 as? CaptureSession.Failure, .invalidCorrection) }
        }
        XCTAssertThrowsError(try session.correct(
            message: lines[1].id, text: "Edited", speaker: .other, attribution: .init(quotedLineID: lines[0].id),
            expectedVersion: before.version - 1, at: start
        )) { XCTAssertEqual($0 as? CaptureSession.Failure, .staleVersion) }
        XCTAssertEqual(session.view(at: start), before)
    }

    func testSessionCoverageUsesCurrentScopedRevisionAndExpiresWithSession() throws {
        var session = try makeSession()
        let frame = try frame(["合成片段", "合成片段"], in: session)
        let certainties = [frame.messages[0].id: ContextCoverage.Certainty.ocrUncertain,
                           frame.messages[1].id: .unconfirmed]
        let coverage = try XCTUnwrap(ContextCoverage(
            snapshot: frame, sourceMode: .snapshot, certainties: certainties, gaps: [.before(.outsideSelection)]
        ))
        try session.append(frame, coverage: coverage, at: start)
        let segment = try XCTUnwrap(session.view(at: start)).segments[0]
        let initial = try XCTUnwrap(session.selection(for: segment.id, draft: "", draftVersion: 0, at: start))
        XCTAssertEqual(initial.coverage.observations.map(\.certainty), [.ocrUncertain, .unconfirmed])
        XCTAssertEqual(initial.coverage.sourceMode, .session)
        try session.correct(message: segment.lines[0].id, text: "合成更正", speaker: .unknown,
                            expectedVersion: session.version, at: start)
        let corrected = try XCTUnwrap(session.selection(for: segment.id, draft: "", draftVersion: 0, at: start))
        XCTAssertEqual(corrected.coverage.observations.map(\.certainty), [.confirmed, .unconfirmed])
        XCTAssertFalse(initial.coverage.matches(corrected.snapshot))
        session.revoke()
        XCTAssertNil(session.selection(for: segment.id, draft: "", draftVersion: 0, at: start))
    }

    func testSessionPreservesAndReanchorsCoverageWhenJoiningScreenshots() throws {
        var session = try makeSession()
        let first = try frame(["以前", "收到", "收到"], in: session)
        let earliestGap = ContextCoverage.Gap.before(.unobserved)
        let retainedGap = ContextCoverage.Gap.between(
            after: first.messages[0].id, before: first.messages[1].id, reason: .uncertainAlignment
        )
        try session.append(first, coverage: try coverage(for: first, gaps: [
            earliestGap, retainedGap, .after(.missingFrames),
        ]), at: start)
        let segmentID = try XCTUnwrap(session.view(at: start)?.segments[0].id)
        let initial = try XCTUnwrap(session.selection(for: segmentID, draft: "", draftVersion: 0, at: start))
        XCTAssertEqual(initial.coverage.gaps, [earliestGap, retainedGap, .after(.missingFrames)])

        let second = try frame(["收到", "收到", "之後"], in: session)
        let incomingGap = ContextCoverage.Gap.between(
            after: second.messages[1].id, before: second.messages[2].id, reason: .uncertainAlignment
        )
        try session.append(second, coverage: try coverage(for: second, gaps: [
            .before(.outsideSelection), incomingGap, .after(.outsideSelection),
        ]), confirming: .init(expectedVersion: session.version, count: 2, direction: .newer), at: start)
        let stitched = try XCTUnwrap(session.selection(for: segmentID, draft: "", draftVersion: 0, at: start))
        XCTAssertEqual(stitched.snapshot.messages.map(\.id), first.messages.map(\.id) + [second.messages[2].id])
        XCTAssertEqual(Set(stitched.coverage.gaps), [
            earliestGap, retainedGap, .unknown(.missingFrames),
            .between(after: first.messages[2].id, before: second.messages[2].id, reason: .uncertainAlignment),
            .after(.outsideSelection),
        ])
        XCTAssertFalse(stitched.coverage.historyComplete)
        XCTAssertTrue(stitched.coverage.matches(stitched.snapshot))
        XCTAssertFalse(initial.coverage.matches(stitched.snapshot))
    }

    func testAnOverlappingFrameDoesNotClearAnInternalGapOrDuplicateItsEvidence() throws {
        var session = try makeSession()
        let first = try frame(["合成 A", "合成 B", "合成 C"], in: session)
        let originalGap = ContextCoverage.Gap.between(
            after: first.messages[0].id, before: first.messages[1].id, reason: .uncertainAlignment
        )
        try session.append(first, coverage: try coverage(for: first, gaps: [originalGap]), at: start)
        let segmentID = try XCTUnwrap(session.view(at: start)?.segments[0].id)
        let second = try frame(["合成 A", "合成 B"], in: session)
        let incomingGap = ContextCoverage.Gap.between(
            after: second.messages[0].id, before: second.messages[1].id, reason: .uncertainAlignment
        )
        try session.append(second, coverage: try coverage(for: second, gaps: [incomingGap]),
                           confirming: .init(expectedVersion: session.version, count: 2, direction: .older), at: start)
        let stitched = try XCTUnwrap(session.selection(for: segmentID, draft: "", draftVersion: 0, at: start))
        XCTAssertEqual(stitched.snapshot.messages.map(\.id), first.messages.map(\.id))
        XCTAssertEqual(stitched.coverage.gaps, [originalGap])
    }

    func testImageOCRCacheReusesRecognitionWithoutMergingFramesOrCrossingLease() throws {
        var session = try makeSession()
        let bytes = try SyntheticFrame.png(SyntheticFrame.render(lines: [
            .init("明天下午見", speaker: .other, y: 550)
        ]))
        let changedBytes = try SyntheticFrame.png(SyntheticFrame.render(lines: [
            .init("早上三點見", speaker: .other, y: 550)
        ]))
        var runs = 0
        let recognize: (ContextParser.ImportedFrame) throws -> [RecognizedLine] = { _ in
            runs += 1
            return [RecognizedLine(text: "合成片段", bounds: CGRect(x: 0.1, y: 0.5, width: 0.3, height: 0.1),
                                   confidence: 0.8)]
        }
        let firstID = UUID()
        let nextID = UUID()
        let first = try session.recognizeImportedFrame(
            bytes, frameID: firstID, expectedVersion: 0, at: start, recognize: recognize
        )
        let next = try session.recognizeImportedFrame(
            bytes, frameID: nextID, expectedVersion: 0, at: start, recognize: recognize
        )
        XCTAssertEqual(runs, 1)
        XCTAssertNotEqual(first.messages[0].id, next.messages[0].id)
        XCTAssertEqual(first.messages[0].sourceRef, "\(firstID.uuidString)#0")
        XCTAssertEqual(next.messages[0].sourceRef, "\(nextID.uuidString)#0")

        _ = try session.recognizeImportedFrame(
            changedBytes, frameID: UUID(), expectedVersion: 0, at: start, recognize: recognize
        )
        XCTAssertEqual(runs, 2)
        XCTAssertThrowsError(try session.recognizeImportedFrame(
            bytes, frameID: UUID(), expectedVersion: 1, at: start, recognize: recognize
        )) { XCTAssertEqual($0 as? CaptureSession.Failure, .staleVersion) }
        session.revoke()
        XCTAssertThrowsError(try session.recognizeImportedFrame(
            bytes, frameID: UUID(), expectedVersion: 0, at: start, recognize: recognize
        )) { XCTAssertEqual($0 as? CaptureSession.Failure, .inactive) }
        XCTAssertEqual(runs, 2)
    }

    func testImageOCRCacheKeepsSelectionsSeparate() throws {
        var session = try makeSession()
        let image = try SyntheticFrame.render(lines: [
            .init("Top message", speaker: .other, y: 750),
            .init("Bottom message", speaker: .me, y: 240)
        ])
        let bytes = try SyntheticFrame.png(image)
        var runs = 0
        let recognize: (ContextParser.ImportedFrame) throws -> [RecognizedLine] = { frame in
            runs += 1
            return try ContextParser.recognizeImportedImage(frame)
        }
        let full = try session.recognizeImportedFrame(
            bytes, frameID: UUID(), expectedVersion: 0, at: start, recognize: recognize
        )
        let top = try session.recognizeImportedFrame(
            bytes, region: .topHalf, frameID: UUID(), expectedVersion: 0, at: start, recognize: recognize
        )
        let topAgain = try session.recognizeImportedFrame(
            bytes, region: .topHalf, frameID: UUID(), expectedVersion: 0, at: start, recognize: recognize
        )
        XCTAssertEqual(runs, 2)
        XCTAssertEqual(full.messages.map(\.text), ["Top message", "Bottom message"])
        XCTAssertEqual(top.messages.map(\.text), ["Top message"])
        XCTAssertEqual(topAgain.messages.map(\.text), ["Top message"])
        XCTAssertNotEqual(top.messages.first?.id, topAgain.messages.first?.id)
    }

    func testImageOCRCacheReusesOnlyTheTwoMostRecentChosenRegions() throws {
        var session = try makeSession()
        let bytes = try SyntheticFrame.png(SyntheticFrame.render(lines: [
            .init("Top message", speaker: .other, y: 750),
            .init("Bottom message", speaker: .me, y: 240),
        ]))
        var runs = 0
        let recognize: (ContextParser.ImportedFrame) throws -> [RecognizedLine] = { frame in
            runs += 1
            return try ContextParser.recognizeImportedImage(frame)
        }
        let scan: (inout CaptureSession, ContextParser.ImportRegion, UUID) throws -> ContextDraft = { session, region, frame in
            try session.recognizeImportedFrame(bytes, region: region, frameID: frame,
                                               expectedVersion: 0, at: self.start, recognize: recognize)
        }

        let original = try scan(&session, .topHalf, UUID())
        XCTAssertEqual(try scan(&session, .bottomHalf, UUID()).messages.map(\.text), ["Bottom message"])
        let repeatedID = UUID()
        let repeatedTop = try scan(&session, .topHalf, repeatedID)
        XCTAssertEqual(runs, 2)
        XCTAssertEqual(original.messages.map(\.text), ["Top message"])
        XCTAssertEqual(repeatedTop.messages.map(\.text), original.messages.map(\.text))
        XCTAssertEqual(repeatedTop.messages.map(\.sourceRef), ["\(repeatedID.uuidString)#0"])
        XCTAssertNotEqual(repeatedTop.messages.first?.id, original.messages.first?.id)

        XCTAssertEqual(try scan(&session, .wholeImage, UUID()).messages.map(\.text), ["Top message", "Bottom message"])
        XCTAssertEqual(try scan(&session, .topHalf, UUID()).messages.map(\.text), ["Top message"])
        XCTAssertEqual(runs, 3)
        XCTAssertEqual(try scan(&session, .bottomHalf, UUID()).messages.map(\.text), ["Bottom message"])
        XCTAssertEqual(runs, 4)
        session.revoke()
        XCTAssertThrowsError(try scan(&session, .topHalf, UUID()))
        XCTAssertEqual(runs, 4)
    }

    func testCustomCropCacheStaysWithinExactChosenRegion() throws {
        var session = try makeSession()
        let left = try XCTUnwrap(ContextParser.ImportRectangle(left: 0, top: 0, right: 49, bottom: 100))
        let right = try XCTUnwrap(ContextParser.ImportRectangle(left: 51, top: 0, right: 100, bottom: 100))
        let original = try SyntheticFrame.png(SyntheticFrame.render(lines: [
            .init("Left message", speaker: .other, y: 730),
            .init("Right before", speaker: .me, y: 730),
        ]))
        let outsideChanged = try SyntheticFrame.png(SyntheticFrame.render(lines: [
            .init("Left message", speaker: .other, y: 730),
            .init("Right after", speaker: .me, y: 730),
        ]))
        var runs = 0
        let recognize: (ContextParser.ImportedFrame) throws -> [RecognizedLine] = { selected in
            runs += 1
            return try ContextParser.recognizeImportedImage(selected)
        }
        let initialID = UUID()
        let repeatID = UUID()
        let initial = try session.recognizeImportedFrame(
            original, region: .rectangle(left), frameID: initialID, expectedVersion: 0, at: start, recognize: recognize
        )
        let repeated = try session.recognizeImportedFrame(
            outsideChanged, region: .rectangle(left), frameID: repeatID, expectedVersion: 0, at: start, recognize: recognize
        )
        XCTAssertEqual(initial.messages.map(\.text), ["Left message"])
        XCTAssertEqual(repeated.messages.map(\.text), ["Left message"])
        XCTAssertNotEqual(initial.messages.first?.id, repeated.messages.first?.id)
        XCTAssertEqual(repeated.messages.first?.sourceRef, "\(repeatID.uuidString)#0")
        XCTAssertEqual(runs, 1)

        let newRegion = try session.recognizeImportedFrame(
            outsideChanged, region: .rectangle(right), frameID: UUID(), expectedVersion: 0, at: start, recognize: recognize
        )
        XCTAssertEqual(newRegion.messages.map(\.text), ["Right after"])
        XCTAssertEqual(runs, 2)
    }

    func testImageOCRCacheReusesOnlyAnIdenticalSelectedRegion() throws {
        var session = try makeSession()
        let firstImage = try SyntheticFrame.render(lines: [
            .init("Selected message", speaker: .other, y: 750),
            .init("First ignored message", speaker: .me, y: 240),
        ])
        let outsideChanged = try SyntheticFrame.render(lines: [
            .init("Selected message", speaker: .other, y: 750),
            .init("A different ignored message", speaker: .me, y: 240),
        ])
        let insideChanged = try SyntheticFrame.render(lines: [
            .init("Updated message", speaker: .other, y: 750),
            .init("A different ignored message", speaker: .me, y: 240),
        ])
        let firstBytes = try SyntheticFrame.png(firstImage)
        let changedBytes = try SyntheticFrame.png(outsideChanged)
        XCTAssertNotEqual(firstBytes, changedBytes)
        var runs = 0
        let recognize: (ContextParser.ImportedFrame) throws -> [RecognizedLine] = { frame in
            runs += 1
            return try ContextParser.recognizeImportedImage(frame)
        }

        let firstID = UUID()
        let secondID = UUID()
        let first = try session.recognizeImportedFrame(
            firstBytes, region: .topHalf, frameID: firstID, expectedVersion: 0, at: start, recognize: recognize
        )
        let second = try session.recognizeImportedFrame(
            changedBytes, region: .topHalf, frameID: secondID, expectedVersion: 0, at: start, recognize: recognize
        )

        XCTAssertEqual(first.messages.map(\.text), ["Selected message"])
        XCTAssertEqual(second.messages.map(\.text), ["Selected message"])
        XCTAssertEqual(second.messages.map(\.bounds), first.messages.map(\.bounds))
        XCTAssertEqual(second.messages.map(\.speaker), [.unknown])
        XCTAssertEqual(runs, 1)
        XCTAssertEqual(first.messages.first?.sourceRef, "\(firstID.uuidString)#0")
        XCTAssertEqual(second.messages.first?.sourceRef, "\(secondID.uuidString)#0")
        XCTAssertNotEqual(first.messages.first?.id, second.messages.first?.id)

        let annotatedBytes = try SyntheticFrame.png(outsideChanged, description: "Synthetic metadata")
        XCTAssertNotEqual(annotatedBytes, changedBytes)
        let annotated = try session.recognizeImportedFrame(
            annotatedBytes, region: .topHalf, frameID: UUID(), expectedVersion: 0, at: start, recognize: recognize
        )
        XCTAssertEqual(annotated.messages.map(\.text), ["Selected message"])
        XCTAssertEqual(runs, 1)

        let changed = try session.recognizeImportedFrame(
            SyntheticFrame.png(insideChanged), region: .topHalf, frameID: UUID(),
            expectedVersion: 0, at: start, recognize: recognize
        )
        XCTAssertEqual(changed.messages.map(\.text), ["Updated message"])
        XCTAssertEqual(runs, 2)
    }

    func testImageOCRCacheRequiresMatchingFullFrameGeometry() throws {
        var session = try makeSession()
        let image = try SyntheticFrame.render(lines: [.init("Selected message", speaker: .other, y: 750)])
        let canvas = try XCTUnwrap(CGContext(
            data: nil, width: image.width, height: image.height + 1, bitsPerComponent: 8, bytesPerRow: 0,
            space: try XCTUnwrap(image.colorSpace), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        canvas.setBlendMode(.copy)
        canvas.draw(image, in: CGRect(x: 0, y: 1, width: image.width, height: image.height))
        let taller = try XCTUnwrap(canvas.makeImage())
        var identities: [ContextParser.ImportedFrame.Identity] = []
        let recognize: (ContextParser.ImportedFrame) throws -> [RecognizedLine] = { frame in
            identities.append(frame.identity)
            return try ContextParser.recognizeImportedImage(frame)
        }

        let first = try session.recognizeImportedFrame(
            SyntheticFrame.png(image), region: .topHalf, frameID: UUID(), expectedVersion: 0, at: start, recognize: recognize
        )
        let next = try session.recognizeImportedFrame(
            SyntheticFrame.png(taller), region: .topHalf, frameID: UUID(), expectedVersion: 0, at: start, recognize: recognize
        )
        XCTAssertEqual(identities.count, 2)
        let before = try XCTUnwrap(identities.first)
        let after = try XCTUnwrap(identities.last)
        XCTAssertEqual(before.pixels, after.pixels)
        XCTAssertEqual(before.region, after.region)
        XCTAssertNotEqual(before.frameSize, after.frameSize)
        XCTAssertEqual(first.messages.map(\.text), next.messages.map(\.text))
        XCTAssertNotEqual(first.messages.map(\.bounds), next.messages.map(\.bounds))
    }

    func testCaptureTimestampsAndEvidenceCountAreBounded() throws {
        var session = try makeSession()
        let beforeStart = try frame(["Previous"], in: session, capturedAt: start.addingTimeInterval(-2))
        let future = try frame(["Future"], in: session, capturedAt: start.addingTimeInterval(2))
        for invalid in [beforeStart, future] {
            XCTAssertThrowsError(try session.append(invalid, at: start)) {
                XCTAssertEqual($0 as? CaptureSession.Failure, .invalidObservation)
            }
        }
        try session.append(try frame(Array(repeating: "Same", count: 199), in: session), at: start)
        let next = try frame(["Same"], in: session)
        try session.append(next, confirming: .init(expectedVersion: session.version, count: 1, direction: .newer), at: start)
        let before = try XCTUnwrap(session.view(at: start))
        XCTAssertEqual(before.segments[0].lines.count, 199)
        let excess = try frame(["Same"], in: session)
        XCTAssertThrowsError(try session.append(
            excess, confirming: .init(expectedVersion: session.version, count: 1, direction: .newer), at: start
        )) { XCTAssertEqual($0 as? CaptureSession.Failure, .capacityExceeded) }
        XCTAssertEqual(session.view(at: start), before)
    }

    func testClockRollbackCannotExposeObservationsFromFuture() throws {
        var session = try makeSession()
        let capturedAt = start.addingTimeInterval(10)
        try session.append(try frame(["Future after rollback"], in: session, capturedAt: capturedAt), at: capturedAt)
        let segmentID = try XCTUnwrap(session.view(at: capturedAt)).segments[0].id

        XCTAssertNil(session.snapshot(for: segmentID, draft: "", draftVersion: 0, at: start))
        XCTAssertNil(session.view(at: capturedAt))
    }

    func testClockRollbackAfterReadingSessionRevokesTheLease() throws {
        var session = try makeSession()
        try session.append(try frame(["Synthetic message"], in: session), at: start)
        let latest = start.addingTimeInterval(60)
        let segmentID = try XCTUnwrap(session.view(at: latest)).segments[0].id
        let rollback = start.addingTimeInterval(30)

        XCTAssertTrue(session.selection(for: segmentID, draft: "", draftVersion: 0, at: rollback) == nil)
        XCTAssertTrue(session.view(at: latest) == nil)
        XCTAssertThrowsError(try session.append(try frame(["Later"], in: session), at: latest)) {
            XCTAssertEqual($0 as? CaptureSession.Failure, .inactive)
        }
    }

    func testRecognitionCannotPublishAfterTheWorkerObservesALaterClock() throws {
        var session = try makeSession()
        var worker = session
        let recognizedAt = start.addingTimeInterval(60)
        XCTAssertNotNil(worker.view(at: recognizedAt))

        XCTAssertThrowsError(try session.validateRecognition(from: worker, at: start.addingTimeInterval(30))) {
            XCTAssertEqual($0 as? CaptureSession.Failure, .inactive)
        }
        XCTAssertTrue(session.view(at: recognizedAt) == nil)
    }

    private func makeSession() throws -> CaptureSession {
        try CaptureSession(conversationID: UUID(), startedAt: start, expiresAt: start.addingTimeInterval(300))
    }

    private func coverage(for snapshot: ContextSnapshot, gaps: [ContextCoverage.Gap]) throws -> ContextCoverage {
        try XCTUnwrap(ContextCoverage(
            snapshot: snapshot, sourceMode: .snapshot,
            certainties: Dictionary(uniqueKeysWithValues: snapshot.messages.map { ($0.id, .unconfirmed) }),
            gaps: gaps
        ))
    }

    private func frame(
        _ texts: [String], in session: CaptureSession, conversationID: UUID? = nil,
        sessionID: UUID? = nil, frameID: UUID = UUID(), capturedAt: Date? = nil, layout: SpeakerLayout = .unknown
    ) throws -> ContextSnapshot {
        let lines = texts.enumerated().map { index, text in
            RecognizedLine(
                text: text, bounds: CGRect(x: 0.1, y: 0.9 - Double(index) / Double(texts.count) * 0.8, width: 0.25, height: 0.02),
                confidence: 1
            )
        }
        return try ContextParser.parse(lines: lines, frameID: frameID, layout: layout).confirm(
            conversationID: conversationID ?? session.conversationID, sessionID: sessionID ?? session.id,
            version: session.version, draftVersion: 0, observedAt: capturedAt ?? start, draft: ""
        )
    }
}
