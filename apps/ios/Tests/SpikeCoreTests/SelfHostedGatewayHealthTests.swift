import Foundation
import XCTest
@testable import SpikeCore

final class SelfHostedGatewayHealthTests: XCTestCase {
    private let endpoint = URL(string: "http://127.0.0.1:8765/healthz")!
    private let healthyBody = Data(#"{"status":"ok"}"#.utf8)

    func testProbeSendsNoCredentialOrContextToFixedLoopbackAddress() {
        let request = SelfHostedGatewayHealth.loopback.request
        XCTAssertNil(SelfHostedGatewayHealth.loopback.normalizedOrigin)
        XCTAssertEqual(request.url, endpoint)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertFalse(request.httpShouldHandleCookies)
    }

    func testOnlyExpectedGatewayHealthResponseCountsAsReachable() {
        XCTAssertTrue(SelfHostedGatewayHealth.loopback.isHealthy(healthyBody, response: response()))
        XCTAssertFalse(SelfHostedGatewayHealth.loopback.isHealthy(healthyBody, response: response(status: 307)))
        XCTAssertFalse(SelfHostedGatewayHealth.loopback.isHealthy(healthyBody, response: response(status: 503)))
        XCTAssertFalse(SelfHostedGatewayHealth.loopback.isHealthy(healthyBody, response: response(contentType: "text/html")))
        XCTAssertFalse(SelfHostedGatewayHealth.loopback.isHealthy(
            healthyBody, response: response(url: endpoint.appending(path: "other"))
        ))
        XCTAssertFalse(SelfHostedGatewayHealth.loopback.isHealthy(
            Data(#"{"status":"ok","unexpected":true}"#.utf8), response: response()
        ))
        XCTAssertFalse(SelfHostedGatewayHealth.loopback.isHealthy(Data(#"{"status":"down"}"#.utf8), response: response()))
        XCTAssertFalse(SelfHostedGatewayHealth.loopback.isHealthy(
            healthyBody + Data(repeating: 32, count: 128), response: response()
        ))
    }

    func testAcceptsAnHTTPSOriginAndSendsOnlyTheHealthRequest() throws {
        let probe = try XCTUnwrap(SelfHostedGatewayHealth(origin: " https://gateway.example:8443/ "))
        let url = URL(string: "https://gateway.example:8443/healthz")!
        XCTAssertEqual(probe.normalizedOrigin, "https://gateway.example:8443")
        XCTAssertEqual(probe.request.url, url)
        XCTAssertEqual(probe.request.httpMethod, "GET")
        XCTAssertNil(probe.request.httpBody)
        XCTAssertNil(probe.request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertFalse(probe.request.httpShouldHandleCookies)
        XCTAssertTrue(probe.isHealthy(healthyBody, response: response(url: url)))
        XCTAssertFalse(probe.isHealthy(healthyBody, response: response()))
    }

    func testRejectsOriginsThatCouldCarrySecretsOrRequestAnUnexpectedResource() {
        for value in [
            "", "http://gateway.example", "gateway.example", "https:///gateway.example",
            "https://user:token@gateway.example", "https://@gateway.example", "https://gateway.example/admin",
            "https://gateway.example/?token=secret", "https://gateway.example/#key", "https://gateway.example:0",
            "https://gateway.example:65536", "https://gateway.example/%2F",
            "https://gateway.example:", "https://gateway.example:99999999999999999999",
            "https://gateway.example%2Fevil", "https://gateway.example%40evil",
        ] {
            XCTAssertNil(SelfHostedGatewayHealth(origin: value), value)
        }
    }

    private func response(url: URL? = nil, status: Int = 200, contentType: String = "application/json") -> HTTPURLResponse {
        HTTPURLResponse(
            url: url ?? endpoint, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": contentType]
        )!
    }
}
