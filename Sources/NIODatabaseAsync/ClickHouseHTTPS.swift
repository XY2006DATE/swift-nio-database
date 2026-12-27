#if canImport(Security) && canImport(os)
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import Security
import os

/// A profile with a private CA must verify against that root alone. URLSession can
/// reject the connection even after SecTrust accepts it on iOS. Use NIO for the
/// transport while retaining the original SecTrust SSL policy for this profile.
final class ClickHouseHTTPS: Sendable {
    private typealias Connection = NIOAsyncChannel<HTTPClientResponsePart, HTTPClientRequestPart>
    private let context: NIOSSLContext
    private let anchor: Data
    private let host: String
    private let port: Int
    private let timeout: TimeAmount
    private let state = OSAllocatedUnfairLock(initialState: State())
    private struct State {
        var closed = false
        var channel: (any Channel)?
    }

    init(_ config: DatabaseConfiguration) throws {
        guard let ca = config.tlsCACertificateDER, let tls = config.tlsConfiguration else {
            throw DatabaseError.invalidConfiguration
        }
        context = try NIOSSLContext(configuration: tls)
        anchor = ca
        host = config.host
        port = config.port
        timeout = .seconds(Int64(config.connectTimeout))
    }

    /// Bind the identity to the configured name. A matching IP in the certificate
    /// alone must never establish trust for a DNS name resolving to that IP.
    private static func trusted(_ chain: [NIOSSLCertificate], host: String, anchor: Data) -> Bool {
        var certificates = [SecCertificate]()
        for item in chain {
            guard let der = try? item.toDERBytes(),
                  let certificate = SecCertificateCreateWithData(nil, Data(der) as CFData) else { return false }
            certificates.append(certificate)
        }
        let policy = SecPolicyCreateSSL(true, host as CFString)
        var trust: SecTrust?
        guard !certificates.isEmpty,
              let ca = SecCertificateCreateWithData(nil, anchor as CFData),
              SecTrustCreateWithCertificates(certificates as CFArray, policy, &trust) == errSecSuccess,
              let trust,
              SecTrustSetAnchorCertificates(trust, [ca] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess else { return false }
        return SecTrustEvaluateWithError(trust, nil)
    }

    func close() {
        let channel = state.withLock {
            $0.closed = true
            return $0.channel
        }
        channel?.close(promise: nil)
    }

    /// ClickHouse maintains the session by ID. Each statement gets one HTTP
    /// request, with no redirects, retries or reuse of a partially consumed stream.
    func read(_ request: URLRequest, limit: Int) async throws -> DatabaseResult {
        guard let url = request.url, let query = url.query, let body = request.httpBody,
              let auth = request.value(forHTTPHeaderField: "Authorization") else {
            throw DatabaseError.invalidConfiguration
        }
        try Task.checkCancellation()
        let hostname = (try? SocketAddress(ipAddress: host, port: port)) == nil ? host : nil
        let authority = host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        let headers: HTTPHeaders = [
            "Host": authority, "Authorization": auth, "Connection": "close",
            "Content-Type": "text/plain; charset=utf-8", "Content-Length": String(body.count),
            "X-ClickHouse-Format": ClickHouseResponse.format, "Accept-Encoding": "identity"
        ]
        let head = HTTPRequestHead(version: .http1_1, method: .POST, uri: "/?" + query, headers: headers)
        do {
            let connection: Connection = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connectTimeout(timeout)
                .connect(host: host, port: port) { [context, host, anchor] channel in
                    channel.eventLoop.makeCompletedFuture {
                        let pipeline = channel.pipeline.syncOperations
                        let handler = try NIOSSLClientHandler(
                            context: context, serverHostname: hostname,
                            customVerificationCallback: { chain, result in
                                DispatchQueue.global().async {
                                    let valid = Self.trusted(chain, host: host, anchor: anchor)
                                    result.succeed(valid ? .certificateVerified : .failed)
                                }
                            }
                        )
                        try pipeline.addHandler(handler)
                        try pipeline.addHTTPClientHandlers(enableOutboundHeaderValidation: true)
                        return try Connection(wrappingChannelSynchronously: channel)
                    }
                }
            return try await withTaskCancellationHandler {
                try await connection.executeThenClose { input, output in
                    try state.withLock {
                        guard !$0.closed else { throw DatabaseError.closed }
                        $0.channel = connection.channel
                    }
                    defer { state.withLock { $0.channel = nil } }
                    try Task.checkCancellation()
                    try await output.write(contentsOf: [
                        .head(head), .body(.byteBuffer(ByteBuffer(bytes: body))), .end(nil)
                    ])
                    var reader: ClickHouseResponse.Reader?
                    for try await part in input {
                        try Task.checkCancellation()
                        switch part {
                        case .head(let response):
                            guard reader == nil else { throw ClickHouseResponse.invalid }
                            reader = try ClickHouseResponse.Reader(status: Int(response.status.code), limit: limit) {
                                response.headers.first(name: $0)
                            }
                        case .body(let buffer):
                            guard reader != nil else { throw ClickHouseResponse.invalid }
                            for byte in buffer.readableBytesView {
                                if let result = try reader?.append(byte) { return result }
                            }
                        case .end:
                            guard let reader else { throw ClickHouseResponse.invalid }
                            return try reader.finish()
                        }
                    }
                    throw DatabaseError.closed
                }
            } onCancel: { connection.channel.close(promise: nil) }
        } catch {
            try Task.checkCancellation()
            if error is NIOSSLError || error is NIOSSLExtraError { throw DatabaseError.tlsFailed }
            if let error = error as? DatabaseError { throw error }
            if let error = error as? ChannelError, case .connectTimeout = error { throw DatabaseError.timeout }
            throw DatabaseError.connectionFailed
        }
    }
}
#endif
