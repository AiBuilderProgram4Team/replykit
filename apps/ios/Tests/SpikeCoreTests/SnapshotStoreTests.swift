import Foundation
import XCTest
@testable import SpikeCore

final class SnapshotStoreTests: XCTestCase {
    private var directory: URL!
    private var store: SnapshotStore!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var caches: URL { directory.appendingPathComponent("Library/Caches") }
    private var modelFile: URL { caches.appendingPathComponent("model-replies.json") }
    private let replies = [
        OfflineReply(strategy: "Confirm", text: "Three works for me.", tradeoff: "Gives a direct answer."),
        OfflineReply(strategy: "Clarify", text: "Do you mean three today?", tradeoff: "Makes the date clear.")
    ]

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        store = SnapshotStore(container: directory)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testOnlyExplicitWritesReplaceTheSnapshot() throws {
        XCTAssertNil(try store.read(at: now))
        try store.stage("Synthetic: 3 works.", at: now)
        XCTAssertEqual(try store.read(at: now)?.text, "Synthetic: 3 works.")
        try store.stage("Synthetic: 4 also works.", at: now)
        XCTAssertEqual(try store.read(at: now)?.text, "Synthetic: 4 also works.")
    }

    func testStagingUsesTheAppGroupCacheDirectory() throws {
        try store.stage("Synthetic draft", at: now)
        XCTAssertTrue(FileManager.default.fileExists(atPath: caches.appendingPathComponent("manual-context.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("manual-context.json").path))
        XCTAssertEqual(try store.read(at: now)?.text, "Synthetic draft")
    }

    func testLegacySnapshotIsNotReadAndIsRemovedOnRevoke() throws {
        let legacy = directory.appendingPathComponent("manual-context.json")
        let snapshot = ManualSnapshot(text: "Synthetic legacy", createdAt: now)
        try JSONEncoder().encode(snapshot).write(to: legacy)
        XCTAssertNil(try store.read(at: now))
        try store.revoke()
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testSnapshotExpiresAndDoesNotAppearBeforeItWasCreated() throws {
        try store.stage("Synthetic draft", at: now)
        XCTAssertNil(try store.read(at: now.addingTimeInterval(-1)))
        XCTAssertNotNil(try store.read(at: now.addingTimeInterval(299)))
        XCTAssertNil(try store.read(at: now.addingTimeInterval(300)))
    }

    func testPreviewShowsOnlyABoundedSingleLineFromTheStagedText() {
        let short = ManualSnapshot(text: "  下午三點\n\t可以嗎？  ", createdAt: now)
        XCTAssertEqual(short.previewText, "下午三點 可以嗎？")

        let emoji = "👩🏼‍💻"
        let long = ManualSnapshot(text: String(repeating: emoji, count: 40), createdAt: now)
        XCTAssertEqual(long.previewText, String(repeating: emoji, count: 28) + "…")
    }

    func testSnapshotEqualityUsesExactTextBytes() {
        let revision = UUID()
        let composed = ManualSnapshot(text: "é", createdAt: now, revision: revision)
        let decomposed = ManualSnapshot(text: "e\u{301}", createdAt: now, revision: revision)
        XCTAssertEqual(composed.text, decomposed.text)
        XCTAssertNotEqual(composed, decomposed)
    }

    func testRevokePurgesTheSnapshotIdempotently() throws {
        try store.stage("Synthetic draft", at: now)
        try store.revoke()
        try store.revoke()
        XCTAssertNil(try store.read(at: now))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: caches.path).isEmpty)
    }

    func testBlankAndOversizedTextDoNotReplaceValidSnapshot() throws {
        try store.stage("Synthetic draft", at: now)
        XCTAssertThrowsError(try store.stage("  \n", at: now))
        XCTAssertThrowsError(try store.stage(String(repeating: "你", count: 3000), at: now))
        XCTAssertEqual(try store.read(at: now)?.text, "Synthetic draft")
    }

    func testInvalidFilesCannotProvideContext() throws {
        try store.stage("Synthetic draft", at: now)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: caches, includingPropertiesForKeys: nil
        ).first)
        try Data("malformed".utf8).write(to: file)
        XCTAssertNil(try store.read(at: now))
        try Data(repeating: 32, count: 70_000).write(to: file)
        XCTAssertNil(try store.read(at: now))
    }

    func testStagedContextSupportsOfflinePreviewAndExplicitCopyUntilRevoked() throws {
        let keyboardStore = SnapshotStore(container: directory)
        var app = OfflineAssistance()
        var keyboard = OfflineAssistance()
        try store.stage("Synthetic: Can we practice at three?", at: now)

        keyboard.request(.reply, snapshot: try keyboardStore.read(at: now), at: now)
        XCTAssertNil(app.copy(snapshot: try store.read(at: now), at: now))
        app.request(.reply, snapshot: try store.read(at: now), at: now)
        let copied = try XCTUnwrap(app.copy(snapshot: try store.read(at: now), at: now))
        XCTAssertEqual(keyboard.state, .result(copied))

        try store.revoke()
        keyboard.recheck(snapshot: try keyboardStore.read(at: now), at: now)
        XCTAssertEqual(keyboard.state, .contextChanged)
        XCTAssertNil(app.copy(snapshot: try store.read(at: now), at: now))
    }

    func testModelRepliesBindExactContextWithoutDuplicatingRawText() throws {
        try store.stage("SYNTHETIC-CONFIRMED-CONTEXT", at: now)
        let snapshot = try XCTUnwrap(store.read(at: now))
        try store.saveModelReplies(replies, for: snapshot, at: now)

        let keyboardStore = SnapshotStore(container: directory)
        XCTAssertEqual(try keyboardStore.modelReplies(for: snapshot, at: now), replies)
        let stored = try String(contentsOf: modelFile, encoding: .utf8)
        XCTAssertFalse(stored.contains(snapshot.text))
        let spoof = ManualSnapshot(text: "SYNTHETIC-OTHER-CONTEXT", createdAt: now, revision: snapshot.revision)
        XCTAssertNil(try keyboardStore.modelReplies(for: spoof, at: now))
        XCTAssertThrowsError(try store.saveModelReplies(replies, for: spoof, at: now))
        XCTAssertNil(try keyboardStore.modelReplies(for: snapshot, at: snapshot.expiresAt))

        let contextFile = caches.appendingPathComponent("manual-context.json")
        try JSONEncoder().encode(spoof).write(to: contextFile)
        XCTAssertNil(try keyboardStore.modelReplies(for: snapshot, at: now))
        XCTAssertNil(try keyboardStore.modelReplies(for: spoof, at: now))
    }

    func testReplacingOrRevokingSnapshotPurgesModelReplies() throws {
        try store.stage("SYNTHETIC SAME TEXT", at: now)
        let first = try XCTUnwrap(store.read(at: now))
        try store.saveModelReplies(replies, for: first, at: now)
        let saved = try Data(contentsOf: modelFile)

        try store.stage(first.text, at: now)
        let next = try XCTUnwrap(store.read(at: now))
        XCTAssertNotEqual(next.revision, first.revision)
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelFile.path))
        try saved.write(to: modelFile)
        XCTAssertNil(try store.modelReplies(for: first, at: now))
        XCTAssertNil(try store.modelReplies(for: next, at: now))
        XCTAssertThrowsError(try store.saveModelReplies(replies, for: first, at: now))

        try store.saveModelReplies(replies, for: next, at: now)
        try store.revoke()
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelFile.path))
        XCTAssertNil(try store.modelReplies(for: next, at: now))
    }

    func testModelRepliesRejectMalformedOversizedAndInvalidCandidateSets() throws {
        try store.stage("SYNTHETIC DRAFT", at: now)
        let snapshot = try XCTUnwrap(store.read(at: now))
        let invalid = [
            [],
            [replies[0]],
            [replies[0], replies[0]],
            [OfflineReply(strategy: " ", text: "A draft.", tradeoff: "A tradeoff."), replies[1]],
            [OfflineReply(strategy: "Confirm", text: String(repeating: "x", count: 8192), tradeoff: "A tradeoff."), replies[1]]
        ]
        for candidates in invalid {
            XCTAssertThrowsError(try store.saveModelReplies(candidates, for: snapshot, at: now))
            XCTAssertNil(try store.modelReplies(for: snapshot, at: now))
        }

        try store.saveModelReplies(replies, for: snapshot, at: now)
        for bad in [Data("broken".utf8), Data(repeating: 32, count: 70_000)] {
            try bad.write(to: modelFile)
            XCTAssertNil(try store.modelReplies(for: snapshot, at: now))
        }
        try store.clearModelReplies()
        XCTAssertEqual(try store.read(at: now)?.revision, snapshot.revision)
        XCTAssertNil(try store.modelReplies(for: snapshot, at: now))
    }
}
