import XCTest
@testable import SpikeCore

final class PrivacyPolicyLinkTests: XCTestCase {
    func testOwnerConfiguredHTTPSLinkPreservesTheApprovedAddress() {
        let address = "https://example.com/privacy?language=zh-TW#retention"
        XCTAssertEqual(PrivacyPolicyLink.url(from: address)?.absoluteString, address)
    }

    func testMissingMalformedAndNonHTTPSEntriesHideTheLink() {
        let entries: [String?] = [
            nil, "", "$(COMMUNICATION_PRIVACY_POLICY_URL)", "privacy", "https:///privacy", "http://example.com/privacy",
            "javascript:alert(1)", "https://user@example.com/privacy", "https://example.com/two words",
            "https://example.com/privacy\nhttps://other.example/", "https://example.com:bad/privacy",
            "https://example.com\\privacy", "https://%zz/privacy",
        ]
        for entry in entries {
            XCTAssertNil(PrivacyPolicyLink.url(from: entry), "Unexpected policy link: \(entry ?? "nil")")
        }
    }
}
