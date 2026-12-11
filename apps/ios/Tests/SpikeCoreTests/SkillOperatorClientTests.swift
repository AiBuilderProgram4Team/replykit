import CryptoKit
import Foundation
import XCTest
@testable import SpikeCore

final class SkillOperatorClientTests: XCTestCase {
    private let token = String(repeating: "x", count: 32)
    private let archive = Data("synthetic skill archive".utf8)
    private let reviewID = UUID(uuidString: "819E4E4C-E120-420F-BB33-5F62609F0135")!
    private let generation = UUID(uuidString: "30C80EDC-5F4B-47E8-A8E0-FE095F465A15")!

    func testReviewUploadsOnlyTheSelectedBytesToAnExplicitAuthenticatedLoopback() throws {
        let client = try makeClient()
        let request = try client.reviewRequest(archive)
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:9182/v1/local-skills/review")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/zip")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.timeoutInterval, 10)
        XCTAssertEqual(request.httpBody, archive)

        XCTAssertNil(SkillOperatorClient(environment: [:]))
        for port in ["", "0", "65536", "+9182", " 9182", "https://example.com"] {
            XCTAssertNil(SkillOperatorClient(environment: [
                "REPLYKIT_SKILL_OPERATOR_PORT": port, "REPLYKIT_SKILL_OPERATOR_TOKEN": token,
            ]))
        }
        for candidate in [String(token.dropLast()), token + "\n", token + ":", token + "\r"] {
            XCTAssertNil(SkillOperatorClient(environment: [
                "REPLYKIT_SKILL_OPERATOR_PORT": "9182", "REPLYKIT_SKILL_OPERATOR_TOKEN": candidate,
            ]))
        }
        XCTAssertThrowsError(try client.reviewRequest(Data()))
        XCTAssertThrowsError(try client.reviewRequest(Data(repeating: 0, count: SkillOperatorClient.archiveLimit + 1)))
    }

    func testReviewMustMatchTheBytesAndContainAValidDeclarativePackage() throws {
        let review = try validateReview(wireReview())
        XCTAssertEqual(review.reviewID, reviewID)
        XCTAssertEqual(review.package.pin.name, "synthetic-pacing")
        XCTAssertEqual(review.package.pin.version, "1.0.0")
        XCTAssertEqual(review.package.source, "https://example.invalid/replykit-fixture")
        XCTAssertEqual(review.package.permissions.map(\.rawValue), ["selected_context"])
        XCTAssertEqual(review.package.capabilities.map(\.rawValue), ["reply"])
        XCTAssertEqual(review.guidance, "Offer two short options.")
        XCTAssertNil(review.previousVersion)
        XCTAssertNil(review.permissionChanges)
        XCTAssertNil(review.capabilityChanges)
        var legacy = wireReview()
        legacy.removeValue(forKey: "previous_package")
        XCTAssertNil(try validateReview(legacy).previousPackage)

        XCTAssertThrowsError(try SkillOperatorClient.decodeReview(json(wireReview()), archive: Data([0xFF])))
        var malformed = wireReview()
        malformed["guidance"] = "   "
        XCTAssertThrowsError(try validateReview(malformed))
        malformed = wireReview()
        malformed["previous_version"] = "newest"
        XCTAssertThrowsError(try validateReview(malformed))
        malformed.removeValue(forKey: "previous_version")
        XCTAssertThrowsError(try validateReview(malformed))
        for (key, value): (String, Any) in [
            ("license", ""), ("source_revision", "main"), ("permissions", ["read_real_chat"]),
            ("permissions", ["selected_context", "selected_context"]), ("capabilities", [] as [String]),
            ("context_requirements", ["scoped_memory"]),
        ] {
            malformed = wireReview()
            var package = wirePackage()
            package[key] = value
            malformed["package"] = package
            XCTAssertThrowsError(try validateReview(malformed), key)
        }
    }

    func testUpdatePreviewDescribesOnlyChangesFromTheExactInstalledPackage() throws {
        var wire = wireReview()
        var candidate = wirePackage()
        candidate["pin"] = wirePin(version: "2.0.0", digest: String(repeating: "c", count: 64))
        candidate["permissions"] = [] as [String]
        candidate["context_requirements"] = [] as [String]
        candidate["capabilities"] = ["understand", "review"]
        wire["package"] = candidate
        wire["previous_version"] = "1.0.0"
        let previous: [String: Any] = [
            "pin": wirePin(), "permissions": ["selected_context"], "capabilities": ["reply", "review"],
        ]
        wire["previous_package"] = previous
        let review = try validateReview(wire)
        XCTAssertEqual(review.permissionChanges?.added, [])
        XCTAssertEqual(review.permissionChanges?.removed, ["selected_context"])
        XCTAssertEqual(review.capabilityChanges?.added, ["understand"])
        XCTAssertEqual(review.capabilityChanges?.removed, ["reply"])

        wire["previous_package"] = NSNull()
        XCTAssertThrowsError(try validateReview(wire))
        wire.removeValue(forKey: "previous_package")
        XCTAssertThrowsError(try validateReview(wire))
        wire["previous_package"] = previous
        wire["previous_version"] = "0.9.0"
        XCTAssertThrowsError(try validateReview(wire))
        wire["previous_version"] = "1.0.0"
        var expanded = candidate
        expanded["permissions"] = ["selected_context", "scoped_memory"]
        wire["package"] = expanded
        XCTAssertThrowsError(try validateReview(wire))
        wire["package"] = candidate
        wire["previous_package"] = previous.merging(["capabilities": ["reply", "reply"]]) { _, replacement in replacement }
        XCTAssertThrowsError(try validateReview(wire))
        wire["previous_package"] = previous.merging(["pin": [
            "name": "other-skill", "version": "1.0.0", "digest": String(repeating: "b", count: 64),
        ]]) { _, replacement in replacement }
        XCTAssertThrowsError(try validateReview(wire))
    }

    func testInstallationExplicitlySubmitsTheReviewedIdentityAndRejectsAChangedReceipt() throws {
        let review = try validateReview(wireReview())
        let request = try makeClient().installRequest(review)
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:9182/v1/local-skills/install")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let body = try XCTUnwrap(request.httpBody)
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: body), [
            "review_id": reviewID.uuidString.lowercased(), "archive_digest": review.archiveDigest,
        ])

        let receipt: [String: Any] = ["generation": generation.uuidString, "pins": [wirePin()]]
        XCTAssertEqual(try SkillOperatorClient.decodeInstallation(json(receipt), review: review).generation, generation)
        var mismatched = receipt
        mismatched["pins"] = [wirePin(digest: String(repeating: "c", count: 64))]
        XCTAssertThrowsError(try SkillOperatorClient.decodeInstallation(json(mismatched), review: review))
        mismatched["pins"] = [wirePin(), wirePin()]
        XCTAssertThrowsError(try SkillOperatorClient.decodeInstallation(json(mismatched), review: review))
    }

    func testFileReaderBoundsArchiveBytes() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "fixture.zip")
        let accepted = Data(repeating: 0, count: SkillOperatorClient.archiveLimit)
        try accepted.write(to: file)
        XCTAssertEqual(try SkillOperatorClient.readArchive(at: file), accepted)
        try Data(repeating: 0, count: SkillOperatorClient.archiveLimit + 1).write(to: file)
        XCTAssertThrowsError(try SkillOperatorClient.readArchive(at: file))
        try Data().write(to: file)
        XCTAssertThrowsError(try SkillOperatorClient.readArchive(at: file))
        try accepted.write(to: file)
        let link = directory.appending(path: "linked.zip")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try SkillOperatorClient.readArchive(at: link))
        XCTAssertThrowsError(try SkillOperatorClient.readArchive(at: directory))
        XCTAssertThrowsError(try SkillOperatorClient.readArchive(at: URL(string: "https://example.invalid/archive.zip")!))
    }

    private func makeClient() throws -> SkillOperatorClient {
        try XCTUnwrap(SkillOperatorClient(environment: [
            "REPLYKIT_SKILL_OPERATOR_PORT": "9182", "REPLYKIT_SKILL_OPERATOR_TOKEN": token,
        ]))
    }

    private func validateReview(_ object: [String: Any]) throws -> SkillOperatorClient.Review {
        try SkillOperatorClient.decodeReview(json(object), archive: archive)
    }

    private func wireReview() -> [String: Any] {
        [
            "review_id": reviewID.uuidString,
            "archive_digest": SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined(),
            "package": wirePackage(),
            "guidance": "Offer two short options.",
            "previous_version": NSNull(),
            "previous_package": NSNull(),
        ]
    }

    private func wirePackage() -> [String: Any] {
        [
            "pin": wirePin(),
            "source": "https://example.invalid/replykit-fixture",
            "source_revision": String(repeating: "1", count: 40),
            "license": "MIT",
            "permissions": ["selected_context"],
            "capabilities": ["reply"],
            "context_requirements": ["selected_context"],
            "dependencies": [],
        ]
    }

    private func wirePin(version: String = "1.0.0", digest: String = String(repeating: "b", count: 64)) -> [String: String] {
        ["name": "synthetic-pacing", "version": version, "digest": digest]
    }

    private func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }
}
