#if DEBUG || SWIFT_PACKAGE
import Foundation
import Network
import Security

enum PinnedLocalHTTP {
    private static let maximumHeaderBytes = 4_096

    enum Failure: Error {
        case invalidRequest
        case dispatchDenied
        case invalidResponse
    }

    struct Response {
        let status: Int
        private let fields: [[String]]
        private let body: Data

        init?(_ data: Data) {
            guard let boundary = data.range(of: Data("\r\n\r\n".utf8)), boundary.lowerBound <= maximumHeaderBytes,
                  let header = String(data: data[..<boundary.lowerBound], encoding: .ascii) else { return nil }
            let lines = header.components(separatedBy: "\r\n")
            guard let statusLine = lines.first else { return nil }
            let statusFields = statusLine.split(separator: " ", maxSplits: 2)
            guard statusFields.count >= 2, statusFields[0] == "HTTP/1.1", statusFields[1].count == 3,
                  let status = Int(statusFields[1]) else { return nil }
            self.status = status
            fields = lines.dropFirst().map { $0.split(separator: ":", maxSplits: 1).map(String.init) }
            body = Data(data[boundary.upperBound...])
        }

        func jsonBody(upTo limit: Int) -> Data? {
            guard fields.allSatisfy({ field in
                field.count == 2 && field[0].range(of: #"\A[A-Za-z0-9-]+\z"#, options: .regularExpression) != nil
            }), !fields.contains(where: { $0[0].lowercased() == "transfer-encoding" }) else { return nil }
            let contentLength = fields.filter { $0[0].lowercased() == "content-length" }
            let contentType = fields.filter { $0[0].lowercased() == "content-type" }
            guard contentLength.count == 1,
                  Int(contentLength[0][1].trimmingCharacters(in: .whitespaces)) == body.count,
                  body.count <= limit, contentType.count == 1,
                  contentType[0][1].trimmingCharacters(in: .whitespaces).lowercased() == "application/json"
            else { return nil }
            return body
        }
    }

    static func exchange(to request: URLRequest, leaf: Data, authority: Data, limit: Int,
                         allowDispatch: @Sendable () async -> Bool) async throws -> Response {
        guard let url = request.url, url.scheme == "https", url.user == nil, url.password == nil,
              let host = url.host, let address = IPv4Address(host),
              let portValue = UInt16(exactly: url.port ?? 443), portValue > 0,
              let port = NWEndpoint.Port(rawValue: portValue),
              let authentication = request.value(forHTTPHeaderField: "Authorization"),
              authentication.range(of: #"\ABearer [A-Za-z0-9_-]{32,256}\z"#, options: .regularExpression) != nil,
              let method = request.httpMethod, ["GET", "POST"].contains(method),
              (method == "GET") == (request.httpBody == nil),
              url.query == nil, url.fragment == nil else { throw Failure.invalidRequest }
        let path = url.path(percentEncoded: true)
        guard path.hasPrefix("/"), path.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
            throw Failure.invalidRequest
        }
        let body = request.httpBody ?? Data()
        var lines = ["\(method) \(path) HTTP/1.1", "Host: \(host):\(portValue)",
                     "Authorization: \(authentication)", "Connection: close"]
        if method == "POST" {
            guard let mediaType = request.value(forHTTPHeaderField: "Content-Type"),
                  ["application/json", "application/zip"].contains(mediaType) else { throw Failure.invalidRequest }
            lines += ["Content-Type: \(mediaType)", "Content-Length: \(body.count)"]
        }
        lines += ["", ""]
        let wire = Data(lines.joined(separator: "\r\n").utf8) + body
        let queue = DispatchQueue(label: "local.communication.pinned-local-tls")
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, host)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, completion in
            let trust = sec_trust_copy_ref(trust).takeRetainedValue()
            completion(verify(trust, host: host, leaf: leaf, authority: authority))
        }, queue)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        let connection = NWConnection(host: .ipv4(address), port: port, using: parameters)
        return try await withTaskCancellationHandler {
            defer { connection.cancel() }
            try await waitForTLS(connection, queue: queue)
            guard await allowDispatch() else { throw Failure.dispatchDenied }
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.send(content: wire, completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                })
            }
            var received = Data()
            let maximum = limit + maximumHeaderBytes
            while received.count <= maximum {
                let (chunk, complete) = try await receive(connection, limit: min(4_096, maximum + 1 - received.count))
                received.append(chunk)
                if complete {
                    guard let response = Response(received) else { throw Failure.invalidResponse }
                    return response
                }
            }
            throw Failure.invalidResponse
        } onCancel: {
            connection.cancel()
        }
    }

    private static func waitForTLS(_ connection: NWConnection, queue: DispatchQueue) async throws {
        let (states, update) = AsyncStream.makeStream(of: NWConnection.State.self, bufferingPolicy: .bufferingNewest(1))
        connection.stateUpdateHandler = { update.yield($0) }
        defer {
            connection.stateUpdateHandler = nil
            update.finish()
        }
        try Task.checkCancellation()
        connection.start(queue: queue)
        for await state in states {
            switch state {
            case .ready: return
            case let .waiting(error), let .failed(error): throw error
            case .cancelled: throw CancellationError()
            default: continue
            }
        }
        throw CancellationError()
    }

    private static func verify(_ trust: SecTrust, host: String, leaf: Data, authority: Data) -> Bool {
        guard let anchor = SecCertificateCreateWithData(nil, authority as CFData),
              SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString)) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil),
              let received = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else { return false }
        return SecCertificateCopyData(received) as Data == leaf
    }

    private static func receive(_ connection: NWConnection, limit: Int) async throws -> (Data, Bool) {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: limit) { data, _, isComplete, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: (data ?? Data(), isComplete)) }
            }
        }
    }

}
#endif
