import Foundation

#if canImport(Security) && canImport(os)
import os

/// Use a named HTTP session to keep USE, SET and temporary tables local to
/// this connection. Refuse to silently recreate an expired session or retry SQL.
final class ClickHouseDriver: DatabaseDriver {
    private enum Transport {
        case standard(URLSession)
        case privateCA(ClickHouseHTTPS)

        func close() {
            switch self {
            case .standard(let session): session.invalidateAndCancel()
            case .privateCA(let client): client.close()
            }
        }
    }
    private let transport: Transport
    private let endpoint: URL
    private let authorization: String
    private let onClose: @Sendable () -> Void
    private let active = OSAllocatedUnfairLock(initialState: true)

    private init(_ config: DatabaseConfiguration, onClose: @escaping @Sendable () -> Void) throws {
        var url = URLComponents()
        url.scheme = config.useTLS ? "https" : "http"
        url.host = config.host.contains(":") ? "[\(config.host)]" : config.host
        url.port = config.port
        url.path = "/"
        // Delay HTTP success until the preview fits or starts streaming. Avoid
        // asking the server to spool an unbounded result to a temporary file.
        url.queryItems = [
            URLQueryItem(name: "session_id", value: UUID().uuidString),
            URLQueryItem(name: "session_timeout", value: "600"),
            URLQueryItem(name: "buffer_size", value: String(ClickHouseResponse.maxBytes))
        ]
        guard let endpoint = url.url else { throw DatabaseError.invalidConfiguration }
        self.endpoint = endpoint
        authorization = "Basic " + Data("\(config.username):\(config.password)".utf8).base64EncodedString()
        self.onClose = onClose
        if config.tlsCACertificateDER != nil {
            transport = .privateCA(try ClickHouseHTTPS(config))
        } else {
            let options = URLSessionConfiguration.ephemeral
            options.urlCache = nil
            options.urlCredentialStorage = nil
            options.httpCookieStorage = nil
            options.timeoutIntervalForResource = 3600
            transport = .standard(URLSession(configuration: options, delegate: ClickHouseTrust(), delegateQueue: nil))
        }
    }

    static func connect(_ config: DatabaseConfiguration,
                        onClose: @escaping @Sendable () -> Void) async throws -> ClickHouseDriver {
        let client = try ClickHouseDriver(config, onClose: onClose)
        let hello = try await client.send("SELECT 1 AS connected", limit: 1, loginTimeout: config.connectTimeout)
        guard hello.columns == ["connected"], hello.rows == [["1"]], !hello.truncated else {
            throw DatabaseError.connectionFailed
        }
        if !config.database.isEmpty {
            let name = try DatabaseBrowseQuery.quotedIdentifier(config.database, for: .clickhouse)
            _ = try await client.query("USE \(name)", limit: 1)
        }
        try Task.checkCancellation()
        return client
    }

    deinit { transport.close() }

    var isActive: Bool { active.withLock { $0 } }

    func close() {
        let shouldClose = active.withLock { connected in
            defer { connected = false }
            return connected
        }
        guard shouldClose else { return }
        transport.close()
        onClose()
    }

    func query(_ sql: String, limit: Int) async throws -> DatabaseResult {
        guard isActive else { throw DatabaseError.closed }
        do {
            return try await send(sql, limit: limit)
        } catch {
            // A SQL error leaves the session available for the next query.
            if case DatabaseError.server = error { throw error }
            close()
            throw error
        }
    }

    private func send(_ sql: String, limit: Int, loginTimeout: Int? = nil) async throws -> DatabaseResult {
        let url = loginTimeout == nil ? endpoint.appending(queryItems: [URLQueryItem(name: "session_check", value: "1")]) : endpoint
        var request = URLRequest(url: url, timeoutInterval: TimeInterval(loginTimeout ?? 3600))
        request.httpMethod = "POST"
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue(ClickHouseResponse.format, forHTTPHeaderField: "X-ClickHouse-Format")
        request.httpBody = Data(sql.utf8)
        do {
            try Task.checkCancellation()
            let reply: DatabaseResult
            switch transport {
            case .standard(let session):
                reply = try await ClickHouseResponse.read(request, from: session, limit: limit)
            case .privateCA(let client):
                reply = try await client.read(request, limit: limit)
            }
            try Task.checkCancellation()
            guard isActive else { throw DatabaseError.closed }
            return reply
        } catch let error as URLError {
            try Task.checkCancellation()
            guard isActive else { throw DatabaseError.closed }
            switch error.code {
            case .timedOut: throw DatabaseError.timeout
            case .appTransportSecurityRequiresSecureConnection:
                throw DatabaseError.server(code: "ATS", message: "HTTP blocked by App Transport Security. Use HTTPS with TLS enabled.")
            case .cancelled, .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
                throw DatabaseError.tlsFailed
            default: throw DatabaseError.connectionFailed
            }
        }
    }
}

/// Use system trust for standard HTTPS and never forward credentials to a redirect.
private final class ClickHouseTrust: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust else {
            return completionHandler(.rejectProtectionSpace, nil)
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

#else
/// The HTTP transport requires Apple URLSession streaming and Security trust evaluation.
final class ClickHouseDriver: DatabaseDriver {
    static func connect(_ config: DatabaseConfiguration,
                        onClose: @escaping @Sendable () -> Void) async throws -> ClickHouseDriver {
        throw DatabaseError.server(code: "unsupported-platform", message: "ClickHouse requires Apple URLSession and Security.")
    }

    var isActive: Bool { false }
    func close() {}
    func query(_ sql: String, limit: Int) async throws -> DatabaseResult { throw DatabaseError.closed }
}
#endif

/// TSV keeps decimal and 64-bit values as exact text and encodes SQL NULL
/// separately from the literal strings "NULL", "\N" and an empty field.
enum ClickHouseResponse {
    static let format = "TabSeparatedWithNamesAndTypes"
    static let invalid = DatabaseError.server(
        code: "format", message: "Expected a ClickHouse HTTP response in the default table format. Check the port and omit FORMAT."
    )
    static let maxBytes = 8 * 1024 * 1024

    #if canImport(Security) && canImport(os)
    static func read(_ request: URLRequest, from session: URLSession, limit: Int) async throws -> DatabaseResult {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw invalid }
        defer { bytes.task.cancel() }
        var reader = try Reader(status: http.statusCode, limit: limit) { http.value(forHTTPHeaderField: $0) }
        for try await byte in bytes {
            if let result = try reader.append(byte) { return result }
        }
        return try reader.finish()
    }

    /// Share error mapping and preview bounds between the two streaming HTTP clients.
    struct Reader {
        private let limit: Int
        private let status: Int
        private let code: String?
        private let summary: String?
        private var body = [UInt8]()
        private var lines = 0

        init(status: Int, limit: Int, header: (String) -> String?) throws {
            self.limit = limit
            self.status = status
            code = header("X-ClickHouse-Exception-Code")
            summary = header("X-ClickHouse-Summary")
            if status == 401 || ["192", "193", "194", "516"].contains(code) {
                throw DatabaseError.authenticationFailed
            }
            if code == "372" { throw DatabaseError.closed }
            if code == nil {
                guard status == 200 else { throw serverError() }
                if let type = header("X-ClickHouse-Format"), type != format { throw invalid }
            }
        }

        private func serverError() -> DatabaseError {
            .server(code: code ?? "HTTP \(status)", message: body.isEmpty
                ? HTTPURLResponse.localizedString(forStatusCode: status) : String(decoding: body, as: UTF8.self))
        }

        mutating func append(_ byte: UInt8) throws -> DatabaseResult? {
            if code != nil {
                if byte == 10 || body.count == 1024 { throw serverError() }
            } else if body.count == maxBytes || lines == limit + 2 {
                return try decode(body, limit: limit, truncated: true)
            }
            body.append(byte)
            if byte == 10 { lines += 1 }
            return nil
        }

        func finish() throws -> DatabaseResult {
            if code != nil { throw serverError() }
            if !body.isEmpty { return try decode(body, limit: limit) }
            var affected: Int?
            if let summary,
               let object = try? JSONSerialization.jsonObject(with: Data(summary.utf8)) as? [String: Any],
               let written = object["written_rows"] as? String, let count = Int(written), count > 0 {
                affected = count
            }
            return DatabaseResult(columns: [], rows: [], affectedRows: affected)
        }
    }
    #endif

    static func decode(_ bytes: [UInt8], limit: Int, truncated: Bool = false) throws -> DatabaseResult {
        guard truncated || bytes.last == 10 else { throw invalid }
        let lines = bytes.split(separator: 10, maxSplits: limit + 2, omittingEmptySubsequences: false)
        guard lines.count >= 3 else { throw invalid }
        let header = lines[0].split(separator: 9, maxSplits: 4096, omittingEmptySubsequences: false)
        guard header.count <= 4096 else { throw invalid }
        let columns = header.map(unescaped)
        let types = lines[1].split(separator: 9, maxSplits: header.count, omittingEmptySubsequences: false)
        guard types.count == columns.count, types.allSatisfy({ !$0.isEmpty }) else { throw invalid }
        // Composite values already contain quoted, escaped literals.
        let composite = types.map { type in
            let typeName = String(decoding: type.prefix(32), as: UTF8.self)
            return ["Array(", "Tuple(", "Map(", "Nested(", "JSON"].contains(where: typeName.hasPrefix)
        }
        var remaining = maxBytes
        var rows = [[String?]]()
        for line in lines.dropFirst(2).dropLast() {
            let fields = line.split(separator: 9, maxSplits: columns.count, omittingEmptySubsequences: false)
            guard fields.count == columns.count else { throw invalid }
            remaining -= line.count + fields.count * MemoryLayout<String?>.stride
            guard remaining >= 0 else {
                return DatabaseResult(columns: columns, rows: rows, truncated: true)
            }
            rows.append(fields.enumerated().map { index, field -> String? in
                if field.elementsEqual("\\N".utf8) { return nil }
                return composite[index] ? String(decoding: field, as: UTF8.self) : unescaped(field)
            })
        }
        return DatabaseResult(columns: columns, rows: rows, truncated: truncated || lines.last?.isEmpty == false)
    }

    private static func unescaped(_ field: ArraySlice<UInt8>) -> String {
        if !field.contains(92), let value = String(bytes: field, encoding: .utf8) { return value }
        var result = [UInt8]()
        var escaped = false
        for byte in field {
            if escaped {
                switch byte {
                case 48: result.append(0)
                case 98: result.append(8)
                case 116: result.append(9)
                case 110: result.append(10)
                case 102: result.append(12)
                case 114: result.append(13)
                case 39, 92: result.append(byte)
                default: result.append(92); result.append(byte)
                }
                escaped = false
            } else if byte == 92 {
                escaped = true
            } else {
                result.append(byte)
            }
        }
        if escaped { result.append(92) }
        return String(bytes: result, encoding: .utf8) ?? "base64:" + Data(result).base64EncodedString()
    }
}
