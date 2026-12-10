import Foundation
import XCTest
@testable import SpikeCore

final class SelfHostedGatewayHealthTests: XCTestCase {
    private let endpoint = URL(string: "http://127.0.0.1:8765/healthz")!
    private let healthyBody = Data(#"{"status":"ok"}"#.utf8)

    func testProbeSendsNoCredentialOrContextToFixedLoopbackAddress() {
        let request = SelfHostedGatewayHealth.request
        XCTAssertEqual(request.url, endpoint)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertFalse(request.httpShouldHandleCookies)
    }

    func testOnlyExpectedGatewayHealthResponseCountsAsReachable() {
        XCTAssertTrue(SelfHostedGatewayHealth.isHealthy(healthyBody, response: response()))
        XCTAssertFalse(SelfHostedGatewayHealth.isHealthy(healthyBody, response: response(status: 307)))
        XCTAssertFalse(SelfHostedGatewayHealth.isHealthy(healthyBody, response: response(status: 503)))
        XCTAssertFalse(SelfHostedGatewayHealth.isHealthy(healthyBody, response: response(contentType: "text/html")))
        XCTAssertFalse(SelfHostedGatewayHealth.isHealthy(
            healthyBody, response: response(url: endpoint.appending(path: "other"))
        ))
        XCTAssertFalse(SelfHostedGatewayHealth.isHealthy(
            Data(#"{"status":"ok","unexpected":true}"#.utf8), response: response()
        ))
        XCTAssertFalse(SelfHostedGatewayHealth.isHealthy(Data(#"{"status":"down"}"#.utf8), response: response()))
        XCTAssertFalse(SelfHostedGatewayHealth.isHealthy(
            healthyBody + Data(repeating: 32, count: 128), response: response()
        ))
    }

    private func response(url: URL? = nil, status: Int = 200, contentType: String = "application/json") -> HTTPURLResponse {
        HTTPURLResponse(
            url: url ?? endpoint, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": contentType]
        )!
    }
}
