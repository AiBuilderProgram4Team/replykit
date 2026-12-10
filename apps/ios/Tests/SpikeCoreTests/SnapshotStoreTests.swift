import Foundation
import XCTest
@testable import SpikeCore

final class SnapshotStoreTests: XCTestCase {
    private var directory: URL!
    private var store: SnapshotStore!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var caches: URL { directory.appendingPathComponent("Library/Caches") }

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
}
