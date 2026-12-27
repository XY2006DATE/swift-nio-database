import Foundation
import NIOCore
import NIOSSL

public struct DatabaseConfiguration: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let engine: DatabaseEngine
    public let host: String
    public let port: Int
    public let username: String
    let password: String
    public let database: String
    public let useTLS: Bool
    public let connectTimeout: Int
    let tlsCACertificateDER: Data?
    private let tlsCA: NIOSSLCertificate?

    var tlsConfiguration: TLSConfiguration? {
        guard useTLS else { return nil }
        var settings = TLSConfiguration.makeClientConfiguration()
        if let tlsCA {
            // Replace the default roots, keeping full chain and hostname/IP verification.
            settings.trustRoots = .certificates([tlsCA])
        }
        return settings
    }

    /// Supply a bare hostname or unbracketed IP address. Timeouts are in seconds.
    /// When supplied, tlsCACertificateDER must contain one DER certificate and becomes
    /// this session's only trust anchor. Omitting it preserves system trust.
    public init(engine: DatabaseEngine, host: String, port: Int? = nil, username: String,
                password: String, database: String = "", useTLS: Bool = true, connectTimeout: Int = 20,
                tlsCACertificateDER: Data? = nil) throws {
        let port = port ?? engine.defaultPort(useTLS: useTLS)
        let username = username.isEmpty && (engine == .redis || engine == .clickhouse) ? "default" : username
        guard (1...65535).contains(port), (1...300).contains(connectTimeout),
              (1...255).contains(host.utf8.count),
              !host.unicodeScalars.contains(where: { $0.properties.isWhitespace || "/@?#%\\[]".unicodeScalars.contains($0) }),
              !host.utf8.contains(58) || (try? SocketAddress(ipAddress: host, port: port)) != nil,
              engine.acceptsDatabase(database), engine != .clickhouse || !username.utf8.contains(58),
              !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              [host, username, database].allSatisfy({ $0.rangeOfCharacter(from: .controlCharacters) == nil }),
              !password.utf8.contains(0) else { throw DatabaseError.invalidConfiguration }
        if let der = tlsCACertificateDER {
            // NIOSSL can parse the first certificate in a buffer with trailing data.
            // Require the entire input to encode exactly one DER certificate.
            guard useTLS, !der.isEmpty,
                  let certificate = try? NIOSSLCertificate(bytes: Array(der), format: .der),
                  let encoded = try? certificate.toDERBytes(), der.elementsEqual(encoded)
            else { throw DatabaseError.invalidConfiguration }
            tlsCA = certificate
        } else {
            tlsCA = nil
        }
        self.engine = engine
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.database = engine == .cockroachdb && database.isEmpty ? "defaultdb" : database
        self.tlsCACertificateDER = tlsCACertificateDER
        self.useTLS = useTLS
        self.connectTimeout = connectTimeout
    }

    public var description: String { "DatabaseConfiguration(\(engine), TLS: \(useTLS))" }
    public var debugDescription: String { description }
}

public enum DatabaseError: LocalizedError, Equatable, Sendable {
    case invalidConfiguration, invalidQuery, busy, connectionFailed, authenticationFailed, tlsFailed, timeout, closed
    /// Messages originate at the server and may contain sensitive query fragments.
    case server(code: String, message: String)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration: "Invalid database connection settings."
        case .invalidQuery: "Provide a valid query or command, result limit and timeout."
        case .busy: "A query is already running."
        case .connectionFailed: "Could not connect to the database server."
        case .authenticationFailed: "Database authentication failed."
        case .tlsFailed: "Unable to establish a verified TLS connection."
        case .timeout: "Database operation timed out."
        case .closed: "The database connection is closed."
        case .server(let code, let message): "[\(code)] \(message)"
        }
    }
}

protocol DatabaseDriver: Sendable {
    static func connect(_ config: DatabaseConfiguration, onClose: @escaping @Sendable () -> Void) async throws -> Self
    var isActive: Bool { get }
    func close()
    func query(_ sql: String, limit: Int) async throws -> DatabaseResult
}

/// One authenticated session. The client never retries a statement or command.
/// Cancellation and timeout close the session, even if a write already took effect.
public final class DatabaseClient: @unchecked Sendable {
    private let driver: any DatabaseDriver
    private let lock = NSLock()
    private var closed = false
    private var querying = false

    init(driver: any DatabaseDriver) { self.driver = driver }

    public static func connect(_ config: DatabaseConfiguration,
                               onClose: @escaping @Sendable () -> Void = {}) async throws -> DatabaseClient {
        try Task.checkCancellation()
        // Some transports finish handshakes after cancellation. A late client is released
        // here and closes its channel instead of being installed into a new session.
        let (stream, result) = AsyncThrowingStream<DatabaseClient, Error>.makeStream()
        let login = Task {
            do {
                try Task.checkCancellation()
                let type: any DatabaseDriver.Type = switch config.engine {
                case .mysql, .tidb: MySQLDriver.self
                case .postgresql, .cockroachdb: PostgresDriver.self
                case .redis: RedisDriver.self
                case .clickhouse: ClickHouseDriver.self
                }
                let driver = try await type.connect(config, onClose: onClose)
                let client = DatabaseClient(driver: driver)
                guard client.isActive else { throw DatabaseError.closed }
                result.yield(client)
                result.finish()
            } catch {
                result.finish(throwing: error as? DatabaseError ?? .connectionFailed)
            }
        }
        let timer = Task {
            do { try await Task.sleep(for: .seconds(config.connectTimeout)) }
            catch { return }
            result.finish(throwing: DatabaseError.timeout)
        }
        defer { login.cancel(); timer.cancel() }
        for try await client in stream {
            try Task.checkCancellation()
            return client
        }
        throw CancellationError()
    }

    public var isActive: Bool { lock.withLock { !closed } && driver.isActive }

    public func close() {
        let shouldClose = lock.withLock {
            guard !closed else { return false }
            closed = true
            return true
        }
        if shouldClose { driver.close() }
    }

    deinit { close() }

    /// Runs one SQL statement or Redis command supplied by a trusted caller. Do not interpolate untrusted values.
    /// The limit bounds retained rows, not the work done by the server. Use SQL LIMIT for that.
    public func query(_ sql: String, limit: Int = 500, timeout: Int = 60) async throws -> DatabaseResult {
        try Task.checkCancellation()
        guard (1...10_000).contains(limit),
              sql.utf8.count <= 4 * 1024 * 1024, !sql.utf8.contains(0),
              !sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw DatabaseError.invalidQuery }
        return try await perform(timeout: timeout) { [driver] in
            try await driver.query(sql, limit: limit)
        }
    }

    /// Fetch a single SCAN batch. Continue until the returned cursor is "0",
    /// even when a pattern produced no keys. Keys can contain arbitrary bytes.
    public func scanRedisKeys(cursor: String = "0", pattern: String? = nil, timeout: Int = 60)
        async throws -> (cursor: String, keys: [Data]) {
        guard let redis = driver as? RedisDriver else { throw DatabaseError.invalidQuery }
        return try await perform(timeout: timeout) {
            try await redis.scan(cursor: cursor, pattern: pattern)
        }
    }

    /// Fetch type, TTL and a bounded sample of a single Redis value.
    public func previewRedisKey(_ key: Data, timeout: Int = 60) async throws -> DatabaseResult {
        guard let redis = driver as? RedisDriver, key.count <= 4 * 1024 * 1024 else {
            throw DatabaseError.invalidQuery
        }
        return try await perform(timeout: timeout) {
            try await redis.preview(key: key)
        }
    }

    /// A multi-command preview holds the same session lock and deadline as a single query.
    private func perform<Value: Sendable>(timeout: Int, _ operation: @escaping @Sendable () async throws -> Value)
        async throws -> Value {
        try Task.checkCancellation()
        guard (1...3600).contains(timeout) else { throw DatabaseError.invalidQuery }
        try lock.withLock {
            guard !closed, driver.isActive else { throw DatabaseError.closed }
            guard !querying else { throw DatabaseError.busy }
            querying = true
        }
        defer { lock.withLock { querying = false } }
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Value.self) { group in
                group.addTask {
                    try Task.checkCancellation()
                    return try await operation()
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(timeout))
                    throw DatabaseError.timeout
                }
                defer { group.cancelAll() }
                do {
                    guard let result = try await group.next() else { throw CancellationError() }
                    try Task.checkCancellation()
                    return result
                } catch {
                    if error as? DatabaseError == .timeout { close() }
                    try Task.checkCancellation()
                    throw error
                }
            }
        } onCancel: { self.close() }
    }
}
