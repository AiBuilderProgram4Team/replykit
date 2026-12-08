import Foundation
import XCTest
@testable import SpikeCore

final class SnapshotStoreTests: XCTestCase {
    private var directory: URL!
    private var store: SnapshotStore!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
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

    func testSnapshotExpiresAndDoesNotAppearBeforeItWasCreated() throws {
        try store.stage("Synthetic draft", at: now)
        XCTAssertNil(try store.read(at: now.addingTimeInterval(-1)))
        XCTAssertNotNil(try store.read(at: now.addingTimeInterval(299)))
        XCTAssertNil(try store.read(at: now.addingTimeInterval(300)))
    }

    func testRevokePurgesTheSnapshotIdempotently() throws {
        try store.stage("Synthetic draft", at: now)
        try store.revoke()
        try store.revoke()
        XCTAssertNil(try store.read(at: now))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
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
            at: directory, includingPropertiesForKeys: nil
        ).first)
        try Data("malformed".utf8).write(to: file)
        XCTAssertNil(try store.read(at: now))
        try Data(repeating: 32, count: 70_000).write(to: file)
        XCTAssertNil(try store.read(at: now))
    }
}
