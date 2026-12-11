import CryptoKit
import Foundation
import XCTest
@testable import SpikeCore

final class SkillOperatorClientTests: XCTestCase {
    private let token = String(repeating: "x", count: 32)
    private let archive = Data("synthetic skill archive".utf8)
    private let reviewID = UUID(uuidString: "819E4E4C-E120-420F-BB33-5F62609F0135")!
    private let generation = UUID(uuidString: "30C80EDC-5F4B-47E8-A8E0-FE095F465A15")!

    func testAuthorizedWithdrawalResponseIsDistinctFromOtherFailures() throws {
        let withdrawal = Data(#"{"error":"skill_withdrawn"}"#.utf8)
        XCTAssertThrowsError(try SkillOperatorClient.responseBody(status: 410, jsonBody: withdrawal)) {
            guard case SkillOperatorClient.Failure.skillWithdrawn = $0 else {
                return XCTFail("Expected an explicit skill withdrawal, got \($0)")
            }
        }
        for (status, body) in [
            (409, withdrawal),
            (410, Data(#"{"error":"missing"}"#.utf8)),
            (410, Data(#"{"error":"skill_withdrawn","unexpected":true}"#.utf8)),
            (410, Data(#"{"error":"skill_withdrawn","error":"skill_withdrawn"}"#.utf8)),
            (410, withdrawal + Data(repeating: 0x20, count: 256)),
            (410, nil),
        ] {
            XCTAssertThrowsError(try SkillOperatorClient.responseBody(status: status, jsonBody: body)) {
                guard case SkillOperatorClient.Failure.invalidResponse = $0 else {
                    return XCTFail("Unexpected response classification: \($0)")
                }
            }
        }
        let success = Data("{}".utf8)
        XCTAssertEqual(try SkillOperatorClient.responseBody(status: 200, jsonBody: success), success)
    }

    func testReviewUploadsOnlyTheSelectedBytesToAnExplicitAuthenticatedLoopback() throws {
        let client = try makeClient()
        XCTAssertFalse(client.usesPrivatePairing)
        XCTAssertNil(client.identity)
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

    func testMarketplaceListsBoundedExactPackagesAndReviewsTheChosenArchive() throws {
        let client = try makeClient()
        let request = client.marketplaceRequest()
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:9182/v1/local-skills/marketplace")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")

        let wireEntry = marketplaceEntryWire()
        let catalog = try client.decodeMarketplace(json(["entries": [wireEntry]]))
        let entry = try XCTUnwrap(catalog.first)
        XCTAssertEqual(catalog.count, 1)
        XCTAssertEqual(entry.package.pin.name, "synthetic-pacing")
        XCTAssertEqual(entry.archiveDigest, wireEntry["archive_digest"] as? String)

        let reviewRequest = try client.marketplaceReviewRequest(entry)
        XCTAssertEqual(reviewRequest.url?.absoluteString, "http://127.0.0.1:9182/v1/local-skills/marketplace-review")
        XCTAssertEqual(reviewRequest.httpMethod, "POST")
        XCTAssertEqual(reviewRequest.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(reviewRequest.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(reviewRequest.httpBody)) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["pin", "archive_digest"])
        XCTAssertEqual(body["pin"] as? [String: String], wirePin())
        XCTAssertEqual(body["archive_digest"] as? String, entry.archiveDigest)

        let reviewWire = wireReview().merging(["review_id": reviewID.uuidString.lowercased()]) { _, new in new }
        let review = try client.decodeMarketplaceReview(json(reviewWire), entry: entry)
        XCTAssertEqual(review.package, entry.package)
        XCTAssertEqual(review.archiveDigest, entry.archiveDigest)
        XCTAssertEqual(try client.installRequest(review).url?.lastPathComponent, "install")

        let changedLicense = wirePackage().merging(["license": "Apache-2.0"]) { _, new in new }
        for changedReview in [
            ["archive_digest": String(repeating: "a", count: 64)], ["package": changedLicense],
            ["review_id": reviewID.uuidString.uppercased()], ["unexpected": "extra"],
        ] {
            XCTAssertThrowsError(try client.decodeMarketplaceReview(
                json(reviewWire.merging(changedReview) { _, new in new }), entry: entry
            ))
        }
    }

    func testMarketplaceRejectsMalformedOversizedAndAmbiguousListings() throws {
        let client = try makeClient()
        let wireEntry = marketplaceEntryWire()
        let changedDigest = wirePackage().merging(["pin": wirePin(digest: String(repeating: "a", count: 64))]) { _, new in new }
        let invalidPackage = wirePackage().merging(["unexpected": "extra"]) { _, new in new }
        let manyEntries = (1...33).map { index in
            let package = wirePackage().merging(["pin": wirePin(version: "1.0.\(index)")]) { _, new in new }
            return wireEntry.merging(["package": package]) { _, new in new }
        }
        for entries in [
            [wireEntry, wireEntry], [wireEntry, wireEntry.merging(["package": changedDigest]) { _, new in new }],
            [wireEntry.merging(["archive_digest": "invalid"]) { _, new in new }],
            [wireEntry.merging(["package": invalidPackage]) { _, new in new }], manyEntries,
        ] {
            XCTAssertThrowsError(try client.decodeMarketplace(json(["entries": entries])))
        }
        XCTAssertThrowsError(try client.decodeMarketplace(json(["entries": [], "unexpected": "extra"])))
        XCTAssertThrowsError(try client.decodeMarketplace(Data(repeating: 32, count: 2_097_153)))
        XCTAssertTrue(try client.decodeMarketplace(json(["entries": []])).isEmpty)
    }

    func testMarketplaceReviewRequiresTheSameCurrentPairing() throws {
        let directory = try pairingDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: SkillOperatorClient.pairingFilename)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-11T14:05:00Z"))
        let bytes = try json(pairing())
        try bytes.write(to: file)
        let client = try XCTUnwrap(SkillOperatorClient.paired(at: file, now: now))
        let entry = try XCTUnwrap(client.decodeMarketplace(json(["entries": [marketplaceEntryWire()]])).first)
        XCTAssertNoThrow(try client.marketplaceReviewRequest(entry, at: now))
        try (bytes + Data("\n".utf8)).write(to: file)
        let replacement = try XCTUnwrap(SkillOperatorClient.paired(at: file, now: now))
        for contender in [client, replacement, try makeClient()] {
            XCTAssertThrowsError(try contender.marketplaceReviewRequest(entry, at: now)) {
                guard case SkillOperatorClient.Failure.pairingUnavailable = $0 else {
                    return XCTFail("Expected a stale or different pairing to block marketplace review")
                }
            }
        }
    }

    func testMarketplaceReportOnlySendsTheExactListingAndChosenReason() throws {
        let client = try makeClient()
        let entry = try XCTUnwrap(client.decodeMarketplace(json(["entries": [marketplaceEntryWire()]])).first)
        for reason in SkillOperatorClient.MarketplaceReportReason.allCases {
            let request = try client.marketplaceReportRequest(entry, reason: reason)
            XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:9182/v1/local-skills/marketplace-report")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
            XCTAssertFalse(request.httpShouldHandleCookies)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            XCTAssertEqual(Set(fields.keys), ["pin", "archive_digest", "reason"])
            XCTAssertEqual(fields["pin"] as? [String: String], wirePin())
            XCTAssertEqual(fields["archive_digest"] as? String, entry.archiveDigest)
            XCTAssertEqual(fields["reason"] as? String, reason.rawValue)
        }
        XCTAssertEqual(Set(SkillOperatorClient.MarketplaceReportReason.allCases.map(\.rawValue)),
                       ["security", "privacy", "misleading", "other"])
    }

    func testMarketplaceReportCannotReuseAListingAcrossPairingsOrAfterExpiry() throws {
        let directory = try pairingDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: SkillOperatorClient.pairingFilename)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-11T14:05:00Z"))
        let bytes = try json(pairing())
        try bytes.write(to: file)
        let client = try XCTUnwrap(SkillOperatorClient.paired(at: file, now: now))
        let entry = try XCTUnwrap(client.decodeMarketplace(json(["entries": [marketplaceEntryWire()]])).first)
        XCTAssertNoThrow(try client.marketplaceReportRequest(entry, reason: .privacy, at: now))

        func assertUnavailable(_ contender: SkillOperatorClient, at date: Date) {
            XCTAssertThrowsError(try contender.marketplaceReportRequest(entry, reason: .privacy, at: date)) {
                guard case SkillOperatorClient.Failure.pairingUnavailable = $0 else {
                    return XCTFail("Expected expired or changed pairing to reject the report")
                }
            }
        }

        assertUnavailable(client, at: now.addingTimeInterval(600))
        assertUnavailable(try makeClient(), at: now)
        try (bytes + Data("\n".utf8)).write(to: file)
        assertUnavailable(client, at: now)
        assertUnavailable(try XCTUnwrap(SkillOperatorClient.paired(at: file, now: now)), at: now)
    }

    func testMarketplaceReportRequiresTheExactCanonicalReceipt() throws {
        let id = reviewID.uuidString.lowercased()
        XCTAssertEqual(try SkillOperatorClient.decodeMarketplaceReportReceipt(
            Data(#"{"report_id":"\#(id)","status":"received"}"#.utf8)
        ), reviewID)

        for body in [
            #"{"report_id":"\#(id.uppercased())","status":"received"}"#,
            #"{"report_id":"819e4e4c-e120-120f-bb33-5f62609f0135","status":"received"}"#,
            #"{"report_id":"819e4e4c-e120-420f-1b33-5f62609f0135","status":"received"}"#,
            #"{"report_id":"\#(id)","status":"queued"}"#,
            #"{"report_id":"\#(id)","status":"received","status":"received"}"#,
            #"{"report_id":"\#(id)","status":"received","extra":"value"}"#,
            #"{"status":"received"}"#,
        ] {
            XCTAssertThrowsError(try SkillOperatorClient.decodeMarketplaceReportReceipt(Data(body.utf8)), body)
        }
    }

    func testMarketplaceReportDistinguishesExactStaleAndUnavailableFailures() {
        let stale = Data(#"{"error":"marketplace_entry_unavailable"}"#.utf8)
        let unavailable = Data(#"{"error":"marketplace_reporting_unavailable"}"#.utf8)
        XCTAssertThrowsError(try SkillOperatorClient.responseBody(status: 409, jsonBody: stale, context: .marketplaceReport)) {
            guard case SkillOperatorClient.Failure.marketplaceEntryUnavailable = $0 else {
                return XCTFail("Expected a stale marketplace entry")
            }
        }
        XCTAssertThrowsError(try SkillOperatorClient.responseBody(status: 503, jsonBody: unavailable, context: .marketplaceReport)) {
            guard case SkillOperatorClient.Failure.marketplaceReportingUnavailable = $0 else {
                return XCTFail("Expected marketplace reporting to be unavailable")
            }
        }
        for (status, body) in [(409, unavailable), (503, stale), (503, Data(#"{"error":"marketplace_reporting_unavailable","error":"marketplace_reporting_unavailable"}"#.utf8))] {
            XCTAssertThrowsError(try SkillOperatorClient.responseBody(
                status: status, jsonBody: body, context: .marketplaceReport
            )) {
                guard case SkillOperatorClient.Failure.invalidResponse = $0 else {
                    return XCTFail("Unexpected response classification: \($0)")
                }
            }
        }
    }

    func testMarketplaceReportDistinguishesAnAuthoritativePairingDenial() {
        let blocked = Data(#"{"error":"policy_blocked"}"#.utf8)
        let unauthorized = Data(#"{"error":"unauthorized"}"#.utf8)
        for (status, body) in [(403, blocked), (401, unauthorized)] {
            XCTAssertThrowsError(try SkillOperatorClient.responseBody(
                status: status, jsonBody: body, context: .marketplaceReport
            )) {
                guard case SkillOperatorClient.Failure.pairingUnavailable = $0 else {
                    return XCTFail("Expected the report's pairing to be rejected")
                }
            }
            XCTAssertThrowsError(try SkillOperatorClient.responseBody(status: status, jsonBody: body)) {
                guard case SkillOperatorClient.Failure.invalidResponse = $0 else {
                    return XCTFail("Unexpected response classification: \($0)")
                }
            }
        }
        for (status, body) in [(401, blocked), (403, unauthorized), (403, Data(#"{"error":"policy_blocked","error":"policy_blocked"}"#.utf8))] {
            XCTAssertThrowsError(try SkillOperatorClient.responseBody(
                status: status, jsonBody: body, context: .marketplaceReport
            )) {
                guard case SkillOperatorClient.Failure.invalidResponse = $0 else {
                    return XCTFail("Unexpected response classification: \($0)")
                }
            }
        }
    }

    func testPairedReviewUsesOnlyPrivateHTTPSAndExpiresWithTheExactPairingFile() throws {
        let directory = try pairingDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "replykit-skill-pairing.json")
        let fixture = pairing()
        let bytes = try json(fixture)
        try bytes.write(to: file)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-11T14:05:00Z"))
        let client = try XCTUnwrap(SkillOperatorClient.paired(at: file, now: now))
        XCTAssertTrue(client.usesPrivatePairing)
        XCTAssertNotNil(client.identity)
        XCTAssertEqual(client.identity, SkillOperatorClient.paired(at: file, now: now)?.identity)
        let request = try client.reviewRequest(archive)
        XCTAssertEqual(request.url?.absoluteString, "https://192.168.20.5:9182/v1/local-skills/review")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/zip")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
        XCTAssertEqual(request.httpBody, archive)
        XCTAssertTrue(client.authorizesDispatch(at: now))
        XCTAssertFalse(client.authorizesDispatch(at: now.addingTimeInterval(600)))
        XCTAssertFalse(client.authorizesDispatch(at: now.addingTimeInterval(-301)))

        try (bytes + Data("\n".utf8)).write(to: file)
        XCTAssertNotEqual(client.identity, SkillOperatorClient.paired(at: file, now: now)?.identity)
        XCTAssertFalse(client.authorizesDispatch(at: now))
        try FileManager.default.removeItem(at: file)
        XCTAssertFalse(client.authorizesDispatch(at: now))
    }

    func testPairingRejectsUntrustedOriginsUnknownKeysAndInvalidFiles() throws {
        let directory = try pairingDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "replykit-skill-pairing.json")
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-11T14:05:00Z"))
        let fixture = pairing()
        for origin in [
            "http://192.168.20.5:9182", "https://192.168.20.5", "https://192.168.20.5:0",
            "https://192.168.20.5:65536", "https://192.168.020.5:9182", "https://192.168.20.5:09182",
            "https://127.0.0.1:9182", "https://skill.example.invalid:9182", "https://172.32.0.1:9182",
            "https://192.168.20.5:9182/", "https://192.168.20.5:9182?x=y", "https://192.168.20.5:9182#x",
            "https://user@192.168.20.5:9182", "https://[::1]:9182",
        ] {
            try json(fixture.merging(["origin": origin]) { _, replacement in replacement }).write(to: file)
            XCTAssertNil(SkillOperatorClient.paired(at: file, now: now), origin)
        }
        for (key, invalid) in [
            ("unexpected", "x"), ("certificate", "AA=="), ("certificateAuthority", ""),
            ("token", token + "\n"), ("expiresAt", "2026-12-11T14:16:00Z"),
            ("issuedAt", "2026-12-11T14:07:00Z"), ("issuedAt", "2026-12-11T14:14:30Z"),
        ] {
            try json(fixture.merging([key: invalid]) { _, replacement in replacement }).write(to: file)
            XCTAssertNil(SkillOperatorClient.paired(at: file, now: now), key)
        }
        let encoded = try json(fixture)
        let repeated = Data("{\"token\":\"\(token)\",".utf8) + encoded.dropFirst()
        try repeated.write(to: file)
        XCTAssertNil(SkillOperatorClient.paired(at: file, now: now))
        try Data(repeating: 0, count: 16_385).write(to: file)
        XCTAssertNil(SkillOperatorClient.paired(at: file, now: now))
        try encoded.write(to: file)
        let link = directory.appending(path: "linked-pairing.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertNil(SkillOperatorClient.paired(at: link, now: now))
        XCTAssertNil(SkillOperatorClient.paired(at: directory, now: now))
    }

    func testPairedInstallRejectsAReviewWithoutItsOwnNetworkPairing() throws {
        let directory = try pairingDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "replykit-skill-pairing.json")
        try json(pairing()).write(to: file)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-11T14:05:00Z"))
        let client = try XCTUnwrap(SkillOperatorClient.paired(at: file, now: now))
        let localReview = try validateReview(wireReview())
        XCTAssertThrowsError(try client.installRequest(localReview))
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

    func testInstalledCatalogUsesAuthenticatedGetAndValidatesPinnedDependencies() throws {
        let request = try makeClient().installedRequest()
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:9182/v1/local-skills/installed")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
        XCTAssertNil(request.httpBody)
        XCTAssertNil(request.value(forHTTPHeaderField: "Content-Type"))

        let fixture = catalogWire()
        let catalog = try SkillOperatorClient.decodeCatalog(json(fixture))
        XCTAssertEqual(catalog.generation, generation)
        XCTAssertEqual(catalog.packages.map(\.pin.name), ["synthetic-pacing", "synthetic-dependency"])
        XCTAssertEqual(catalog.rollback?.version, "1.0.0")
        XCTAssertNil(try SkillOperatorClient.decodeCatalog(json([
            "generation": generation.uuidString.lowercased(), "packages": [], "rollback": NSNull(),
        ])).rollback)

        let current = installedPackageWire(version: "2.0.0", digest: "c")
        let dependency = dependencyPackageWire()
        for changes: [String: Any] in [
            ["generation": generation.uuidString],
            ["rollback": wirePin(version: "2.0.0")],
            ["rollback": wirePin(version: "10.0.0")],
            ["packages": [current]],
            ["packages": [current, dependency, dependency]],
            ["packages": [current, dependency.merging(["dependencies": [wirePin(version: "2.0.0", digest: String(repeating: "c", count: 64))]]) { _, new in new }]],
            ["unexpected": true],
        ] {
            XCTAssertThrowsError(try SkillOperatorClient.decodeCatalog(json(fixture.merging(changes) { _, new in new })))
        }
    }

    func testInstalledCatalogAcceptsLargeValidGraphsAndRejectsBodiesOverTwoMiB() throws {
        let pins = (0..<64).map { index in
            wirePin().merging(["name": "synthetic-\(index)"]) { _, new in new }
        }
        let packages = pins.enumerated().map { index, pin in
            wirePackage().merging([
                "pin": pin, "source": String(repeating: "文", count: 2_048),
                "dependencies": Array(pins.prefix(min(index, 16))),
            ]) { _, new in new }
        }
        var body = try json([
            "generation": generation.uuidString.lowercased(), "packages": packages, "rollback": NSNull(),
        ])
        XCTAssertGreaterThan(body.count, 135_168)
        let names = try SkillOperatorClient.decodeCatalog(body).packages.map(\.pin.name)
        XCTAssertEqual(names, (0..<64).map { "synthetic-\($0)" })

        let limit = 2_097_152
        body.append(contentsOf: repeatElement(UInt8(0x20), count: limit - body.count))
        XCTAssertEqual(try SkillOperatorClient.decodeCatalog(body).packages.count, 64)
        body.append(0x20)
        XCTAssertThrowsError(try SkillOperatorClient.decodeCatalog(body)) {
            guard case SkillOperatorClient.Failure.invalidResponse = $0 else {
                return XCTFail("Expected the catalog response boundary to reject the extra byte")
            }
        }
    }

    func testRollbackPreviewAndConfirmationAreBoundToTheExactCatalogAndRestoredPins() throws {
        let client = try makeClient()
        let catalog = try SkillOperatorClient.decodeCatalog(json(catalogWire()))
        let previewRequest = try client.rollbackReviewRequest(catalog)
        XCTAssertEqual(previewRequest.url?.absoluteString, "http://127.0.0.1:9182/v1/local-skills/rollback-review")
        XCTAssertEqual(previewRequest.httpMethod, "POST")
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: XCTUnwrap(previewRequest.httpBody)),
                       ["generation": generation.uuidString.lowercased()])

        let fixture = rollbackReviewWire()
        let review = try SkillOperatorClient.decodeRollbackReview(json(fixture), catalog: catalog)
        XCTAssertEqual(review.current.pin.version, "2.0.0")
        XCTAssertEqual(review.previous.pin.version, "1.0.0")
        XCTAssertEqual(review.permissionChanges.added, [])
        XCTAssertEqual(review.capabilityChanges.added, ["review"])
        XCTAssertEqual(review.capabilityChanges.removed, ["reply"])

        let confirmation = try client.rollbackRequest(review)
        XCTAssertEqual(confirmation.url?.absoluteString, "http://127.0.0.1:9182/v1/local-skills/rollback")
        XCTAssertEqual(confirmation.httpMethod, "POST")
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: XCTUnwrap(confirmation.httpBody)),
                       ["review_id": reviewID.uuidString.lowercased(), "generation": generation.uuidString.lowercased()])
        for changes: [String: Any] in [
            ["generation": reviewID.uuidString.lowercased()],
            ["review_id": reviewID.uuidString],
            ["current": installedPackageWire(version: "2.0.0", digest: "c").merging(["license": "Changed"]) { _, new in new }],
            ["previous": installedPackageWire(version: "1.0.0", digest: "d")],
            ["previous": installedPackageWire(version: "1.0.0", digest: "b").merging(["permissions": ["selected_context", "scoped_memory"]]) { _, new in new }],
            ["previous": installedPackageWire(version: "1.0.0", digest: "b").merging(["dependencies": [wirePin()]]) { _, new in new }],
        ] {
            XCTAssertThrowsError(try SkillOperatorClient.decodeRollbackReview(json(fixture.merging(changes) { _, new in new }), catalog: catalog))
        }
        var dependentCatalog = catalogWire()
        let dependent = wirePackage().merging([
            "pin": ["name": "synthetic-dependent", "version": "1.0.0", "digest": String(repeating: "f", count: 64)],
            "dependencies": [wirePin(version: "2.0.0", digest: String(repeating: "c", count: 64))],
        ]) { _, new in new }
        dependentCatalog["packages"] = [installedPackageWire(version: "2.0.0", digest: "c"), dependencyPackageWire(), dependent]
        let blockedCatalog = try SkillOperatorClient.decodeCatalog(json(dependentCatalog))
        XCTAssertThrowsError(try SkillOperatorClient.decodeRollbackReview(json(fixture), catalog: blockedCatalog))

        let newGeneration = "200e5bf2-628b-4a2a-ae24-1d0187769331"
        let restored = [wirePin(), dependencyPinWire()]
        let response: [String: Any] = ["generation": newGeneration, "pins": restored]
        let receipt = try SkillOperatorClient.decodeRollback(json(response), review: review)
        XCTAssertEqual(receipt.pins, [review.previous.pin, catalog.packages[1].pin])
        for changes: [String: Any] in [
            ["generation": generation.uuidString.lowercased()],
            ["pins": [wirePin()]],
            ["pins": [wirePin(digest: String(repeating: "f", count: 64)), dependencyPinWire()]],
            ["pins": restored + [wirePin()]],
        ] {
            XCTAssertThrowsError(try SkillOperatorClient.decodeRollback(json(response.merging(changes) { _, new in new }), review: review))
        }
    }

    func testPairedRollbackRejectsCatalogAndPreviewFromOutsideThePairing() throws {
        let directory = try pairingDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "replykit-skill-pairing.json")
        try json(pairing()).write(to: file)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-11T14:05:00Z"))
        let client = try XCTUnwrap(SkillOperatorClient.paired(at: file, now: now))
        let catalog = try SkillOperatorClient.decodeCatalog(json(catalogWire()))
        let review = try SkillOperatorClient.decodeRollbackReview(json(rollbackReviewWire()), catalog: catalog)
        XCTAssertThrowsError(try client.rollbackReviewRequest(catalog)) {
            guard case SkillOperatorClient.Failure.pairingUnavailable = $0 else { return XCTFail("Catalog was not pairing-bound") }
        }
        XCTAssertThrowsError(try client.rollbackRequest(review)) {
            guard case SkillOperatorClient.Failure.pairingUnavailable = $0 else { return XCTFail("Preview was not pairing-bound") }
        }
    }

    func testRemovalBindsOneInstalledRevisionAndAcceptsOnlyItsExactRemainingCatalog() throws {
        let client = try makeClient()
        let catalog = try SkillOperatorClient.decodeCatalog(json(catalogWire()))
        let target = catalog.packages[0].pin
        let request = try client.removalReviewRequest(target, in: catalog)
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:9182/v1/local-skills/removal-review")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["generation", "pin"])
        XCTAssertEqual(fields["generation"] as? String, generation.uuidString.lowercased())
        XCTAssertEqual(fields["pin"] as? [String: String], wirePin(version: "2.0.0", digest: String(repeating: "c", count: 64)))

        var wire = rollbackReviewWire()
        wire["previous"] = nil
        let review = try SkillOperatorClient.decodeRemovalReview(json(wire), catalog: catalog, pin: target)
        XCTAssertEqual(review.current.pin, target)
        let confirmation = try client.removalRequest(review)
        XCTAssertEqual(confirmation.url?.absoluteString, "http://127.0.0.1:9182/v1/local-skills/remove")
        XCTAssertEqual(confirmation.httpMethod, "POST")
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: XCTUnwrap(confirmation.httpBody)),
                       ["review_id": reviewID.uuidString.lowercased(), "generation": generation.uuidString.lowercased()])

        for changes: [String: Any] in [
            ["generation": reviewID.uuidString.lowercased()],
            ["review_id": "819e4e4c-e120-320f-bb33-5f62609f0135"],
            ["current": dependencyPackageWire()],
            ["current": installedPackageWire(version: "2.0.0", digest: "c").merging(["license": "Changed"]) { _, new in new }],
            ["current": installedPackageWire(version: "2.0.0", digest: "c").merging(["unexpected": true]) { _, new in new }],
            ["previous": dependencyPackageWire()],
        ] {
            XCTAssertThrowsError(try SkillOperatorClient.decodeRemovalReview(
                json(wire.merging(changes) { _, new in new }), catalog: catalog, pin: target
            ))
        }
        XCTAssertThrowsError(try client.removalReviewRequest(target, in: SkillOperatorClient.decodeCatalog(json([
            "generation": generation.uuidString.lowercased(), "packages": [dependencyPackageWire()], "rollback": NSNull(),
        ]))))
        let dependentReview = wire.merging(["current": dependencyPackageWire()]) { _, new in new }
        XCTAssertThrowsError(try SkillOperatorClient.decodeRemovalReview(
            json(dependentReview), catalog: catalog, pin: catalog.packages[1].pin
        ))

        let newGeneration = "200e5bf2-628b-4a2a-ae24-1d0187769331"
        let response: [String: Any] = ["generation": newGeneration, "pins": [dependencyPinWire()]]
        let remaining = try SkillOperatorClient.decodeRemoval(json(response), review: review)
        XCTAssertEqual(remaining.generation, UUID(uuidString: newGeneration))
        XCTAssertEqual(remaining.packages, [catalog.packages[1]])
        XCTAssertNil(remaining.rollback)
        for changes: [String: Any] in [
            ["generation": generation.uuidString.lowercased()],
            ["generation": "200e5bf2-628b-3a2a-ae24-1d0187769331"],
            ["pins": []],
            ["pins": [dependencyPinWire(), dependencyPinWire()]],
            ["pins": [dependencyPinWire().merging(["digest": String(repeating: "c", count: 64)]) { _, new in new }]],
            ["pins": [dependencyPinWire().merging(["unexpected": "true"]) { _, new in new }]],
            ["pins": [wirePin(version: "2.0.0", digest: String(repeating: "c", count: 64)), dependencyPinWire()]],
        ] {
            XCTAssertThrowsError(try SkillOperatorClient.decodeRemoval(
                json(response.merging(changes) { _, new in new }), review: review
            ))
        }
    }

    func testPairedRemovalRejectsCatalogAndPreviewFromOutsideThePairing() throws {
        let directory = try pairingDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "replykit-skill-pairing.json")
        try json(pairing()).write(to: file)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-11T14:05:00Z"))
        let client = try XCTUnwrap(SkillOperatorClient.paired(at: file, now: now))
        let catalog = try SkillOperatorClient.decodeCatalog(json(catalogWire()))
        let target = catalog.packages[0].pin
        var wire = rollbackReviewWire()
        wire["previous"] = nil
        let review = try SkillOperatorClient.decodeRemovalReview(json(wire), catalog: catalog, pin: target)
        XCTAssertThrowsError(try client.removalReviewRequest(target, in: catalog, at: now)) {
            guard case SkillOperatorClient.Failure.pairingUnavailable = $0 else { return XCTFail("Catalog was not pairing-bound") }
        }
        XCTAssertThrowsError(try client.removalRequest(review, at: now)) {
            guard case SkillOperatorClient.Failure.pairingUnavailable = $0 else { return XCTFail("Preview was not pairing-bound") }
        }
    }

    func testRemovalErrorsIdentifyStaleApprovalAndUnavailableRevisions() throws {
        let stale = Data(#"{"error":"review_stale"}"#.utf8)
        let unavailable = Data(#"{"error":"removal_unavailable"}"#.utf8)
        let blocked = Data(#"{"error":"policy_blocked"}"#.utf8)
        XCTAssertThrowsError(try SkillOperatorClient.responseBody(status: 409, jsonBody: stale, context: .removal)) {
            guard case SkillOperatorClient.Failure.removalReviewStale = $0 else { return XCTFail("Expected stale removal review") }
        }
        XCTAssertThrowsError(try SkillOperatorClient.responseBody(status: 409, jsonBody: unavailable, context: .removal)) {
            guard case SkillOperatorClient.Failure.removalUnavailable = $0 else { return XCTFail("Expected unavailable removal") }
        }
        XCTAssertThrowsError(try SkillOperatorClient.responseBody(status: 403, jsonBody: blocked, context: .removal)) {
            guard case SkillOperatorClient.Failure.pairingUnavailable = $0 else { return XCTFail("Expected pairing failure") }
        }
        let invalid: [(Int, Data, SkillOperatorClient.ResponseContext)] = [
            (409, stale, .standard), (409, unavailable, .marketplaceReport),
            (409, blocked, .removal), (403, unavailable, .removal),
            (409, Data(#"{"error":"review_stale","error":"review_stale"}"#.utf8), .removal),
        ]
        for (status, body, context) in invalid {
            XCTAssertThrowsError(try SkillOperatorClient.responseBody(status: status, jsonBody: body, context: context)) {
                guard case SkillOperatorClient.Failure.invalidResponse = $0 else { return XCTFail("Expected an invalid response") }
            }
        }
    }

    func testActivationPreviewRequiresExactInstalledVersionAndSelectedAction() throws {
        let client = try makeClient()
        let catalog = try SkillOperatorClient.decodeCatalog(json(catalogWire()))
        let pin = try XCTUnwrap(catalog.packages.first?.pin)
        let request = try client.activationReviewRequest(pin, action: .reply, catalog: catalog)
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:9182/v1/local-skills/activation-review")
        XCTAssertEqual(request.httpMethod, "POST")
        let body = try XCTUnwrap(request.httpBody)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["generation", "pin", "action"])
        XCTAssertEqual(fields["generation"] as? String, generation.uuidString.lowercased())
        XCTAssertEqual(fields["pin"] as? [String: String], wirePin(version: "2.0.0", digest: String(repeating: "c", count: 64)))
        XCTAssertEqual(fields["action"] as? String, "reply")
        XCTAssertThrowsError(try client.activationReviewRequest(pin, action: .understand, catalog: catalog))

        let fixture = activationReviewWire()
        let review = try SkillOperatorClient.decodeActivationReview(json(fixture), catalog: catalog,
                                                                    pin: pin, action: .reply)
        XCTAssertEqual(review.package.pin, pin)
        XCTAssertEqual(review.action, .reply)
        XCTAssertEqual(review.guidance, "Offer two concise options.")
        for changes: [String: Any] in [
            ["generation": reviewID.uuidString.lowercased()],
            ["action": "review"],
            ["package": installedPackageWire(version: "1.0.0", digest: "b")],
            ["guidance": " "],
            ["guidance": String(repeating: "字", count: 6_000)],
            ["excerpt": "private input"],
        ] {
            XCTAssertThrowsError(try SkillOperatorClient.decodeActivationReview(json(fixture.merging(changes) { _, new in new }),
                                                                                 catalog: catalog, pin: pin, action: .reply))
        }
    }

    func testActivationLeaseKeepsExactReviewedArtifactAndDoesNotExtendOnCheck() throws {
        let client = try makeClient()
        let catalog = try SkillOperatorClient.decodeCatalog(json(catalogWire()))
        let pin = try XCTUnwrap(catalog.packages.first?.pin)
        let review = try SkillOperatorClient.decodeActivationReview(json(activationReviewWire()), catalog: catalog,
                                                                    pin: pin, action: .reply)
        let now = Date(timeIntervalSince1970: 100)
        let activate = try client.activationRequest(review)
        XCTAssertEqual(activate.url?.absoluteString, "http://127.0.0.1:9182/v1/local-skills/activate")
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: XCTUnwrap(activate.httpBody)), [
            "review_id": reviewID.uuidString.lowercased(), "generation": generation.uuidString.lowercased(),
        ])
        let fixture = activationLeaseWire()
        let skill = try SkillOperatorClient.decodeActivation(json(fixture), review: review, at: now)
        XCTAssertEqual(skill.pin, pin)
        XCTAssertEqual(skill.action, .reply)
        XCTAssertEqual(skill.guidance, review.guidance)
        XCTAssertEqual(skill.expiresAt, now.addingTimeInterval(120))
        XCTAssertFalse(skill.isCurrent(at: now.addingTimeInterval(-1)))
        let pairingDeadline = now.addingTimeInterval(30)
        let limited = try SkillOperatorClient.decodeActivation(json(fixture), review: review,
                                                               at: now, notAfter: pairingDeadline)
        XCTAssertEqual(limited.expiresAt, pairingDeadline)
        XCTAssertThrowsError(try SkillOperatorClient.decodeActivation(json(fixture), review: review, at: now, notAfter: now))

        let later = now.addingTimeInterval(1)
        let status = try client.activationStatusRequest(skill, at: later)
        let deactivate = try client.deactivationRequest(skill)
        XCTAssertEqual(status.url?.lastPathComponent, "activation-status")
        XCTAssertEqual(deactivate.url?.lastPathComponent, "deactivate")
        for request in [status, deactivate] {
            XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody)), [
                "activation_id": activationID, "generation": generation.uuidString.lowercased(),
            ])
        }
        XCTAssertNoThrow(try SkillOperatorClient.validateActivationResponse(json(fixture), matches: skill, at: later))
        XCTAssertEqual(skill.expiresAt, now.addingTimeInterval(120))
        XCTAssertThrowsError(try client.activationStatusRequest(skill, at: skill.expiresAt))
        XCTAssertThrowsError(try SkillOperatorClient.validateActivationResponse(json(fixture), matches: skill, at: skill.expiresAt))
        XCTAssertNoThrow(try SkillOperatorClient.decodeDeactivation(json(["revoked": true])))
        XCTAssertThrowsError(try SkillOperatorClient.decodeDeactivation(json(["revoked": false])))
        for changes: [String: Any] in [
            ["activation_id": reviewID.uuidString],
            ["expires_in": 0],
            ["expires_in": 121],
            ["generation": reviewID.uuidString.lowercased()],
            ["pin": wirePin()],
            ["action": "review"],
        ] {
            let malformed = try json(fixture.merging(changes) { _, new in new })
            XCTAssertThrowsError(try SkillOperatorClient.decodeActivation(malformed, review: review, at: now))
            XCTAssertThrowsError(try SkillOperatorClient.validateActivationResponse(malformed, matches: skill, at: later))
        }
        let otherLease = try json(fixture.merging(["activation_id": reviewID.uuidString.lowercased()]) { _, new in new })
        XCTAssertThrowsError(try SkillOperatorClient.validateActivationResponse(otherLease, matches: skill, at: later))
    }

    func testPairedActivationRejectsCatalogPreviewAndLeaseFromOutsideThePairing() throws {
        let directory = try pairingDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "replykit-skill-pairing.json")
        try json(pairing()).write(to: file)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-11T14:05:00Z"))
        let client = try XCTUnwrap(SkillOperatorClient.paired(at: file, now: now))
        let catalog = try SkillOperatorClient.decodeCatalog(json(catalogWire()))
        let pin = try XCTUnwrap(catalog.packages.first?.pin)
        let review = try SkillOperatorClient.decodeActivationReview(json(activationReviewWire()), catalog: catalog,
                                                                    pin: pin, action: .reply)
        let skill = try SkillOperatorClient.decodeActivation(json(activationLeaseWire()), review: review, at: now)
        for request in [
            { try client.activationReviewRequest(pin, action: .reply, catalog: catalog) },
            { try client.activationRequest(review) },
            { try client.activationStatusRequest(skill, at: now) },
            { try client.deactivationRequest(skill) },
        ] {
            XCTAssertThrowsError(try request()) {
                guard case SkillOperatorClient.Failure.pairingUnavailable = $0 else {
                    return XCTFail("Expected the activation request to require matching pairing")
                }
            }
        }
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

    private func pairingDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func pairing() -> [String: String] {
        let certificate = "MIIBljCCATugAwIBAgIUYXGmQ9JV9uy3lGQMEssvEDwIosgwCgYIKoZIzj0EAwIwIDEeMBwGA1UEAwwVUmVwbHlLaXQtUGFpcmluZy1UZXN0MB4XDTI2MTIxMTEzMTc1OFoXDTI2MTIxMjEzMTc1OFowIDEeMBwGA1UEAwwVUmVwbHlLaXQtUGFpcmluZy1UZXN0MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEYeQlOF3NEky5JmDzzEKhU07VtONqQTbmJcKsHOjz8RY9qPaB6lpwjz5sNX3Da7krTIaT8rQlqqL1p8dvGzdhRqNTMFEwHQYDVR0OBBYEFBcXZhwTZRPm4Htx9K0F/JNPL/A2MB8GA1UdIwQYMBaAFBcXZhwTZRPm4Htx9K0F/JNPL/A2MA8GA1UdEwEB/wQFMAMBAf8wCgYIKoZIzj0EAwIDSQAwRgIhAL1JWELbdOglQfLxztf7ngQWRXRAJp3aZZ3uPox65rzZAiEAz+ufLzrtMEo1tIQctwTegxavnl/squHIi+3+aRXrG4U="
        return [
            "origin": "https://192.168.20.5:9182", "token": token,
            "certificate": certificate, "certificateAuthority": certificate,
            "issuedAt": "2026-12-11T14:00:00Z", "expiresAt": "2026-12-11T14:15:00Z",
        ]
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

    private func marketplaceEntryWire() -> [String: Any] {
        ["package": wirePackage(), "archive_digest": SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()]
    }

    private func catalogWire() -> [String: Any] {
        [
            "generation": generation.uuidString.lowercased(),
            "packages": [installedPackageWire(version: "2.0.0", digest: "c"), dependencyPackageWire()],
            "rollback": wirePin(),
        ]
    }

    private func rollbackReviewWire() -> [String: Any] {
        [
            "review_id": reviewID.uuidString.lowercased(),
            "generation": generation.uuidString.lowercased(),
            "current": installedPackageWire(version: "2.0.0", digest: "c"),
            "previous": installedPackageWire(version: "1.0.0", digest: "b").merging(["capabilities": ["review"]]) { _, new in new },
        ]
    }

    private var activationID: String { "58e22d31-d0f4-4d85-91fd-5bf5e78c9472" }

    private func activationReviewWire() -> [String: Any] {
        [
            "review_id": reviewID.uuidString.lowercased(), "generation": generation.uuidString.lowercased(),
            "package": installedPackageWire(version: "2.0.0", digest: "c"),
            "action": "reply", "guidance": "Offer two concise options.",
        ]
    }

    private func activationLeaseWire() -> [String: Any] {
        [
            "activation_id": activationID, "generation": generation.uuidString.lowercased(),
            "pin": wirePin(version: "2.0.0", digest: String(repeating: "c", count: 64)),
            "action": "reply", "expires_in": 120,
        ]
    }

    private func installedPackageWire(version: String, digest: String) -> [String: Any] {
        wirePackage().merging([
            "pin": wirePin(version: version, digest: String(repeating: digest, count: 64)),
            "dependencies": [dependencyPinWire()],
        ]) { _, new in new }
    }

    private func dependencyPackageWire() -> [String: Any] {
        wirePackage().merging(["pin": dependencyPinWire()]) { _, new in new }
    }

    private func dependencyPinWire() -> [String: String] {
        ["name": "synthetic-dependency", "version": "1.0.0", "digest": String(repeating: "e", count: 64)]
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
