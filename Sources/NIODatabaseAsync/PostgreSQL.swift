import Foundation
import Logging
import NIOCore
import NIOSSL
import PostgresNIO

struct PostgresDriver: DatabaseDriver {
    private let connection: PostgresConnection
    private static let logger = Logger(label: "NIODatabaseAsync.Postgres") { _ in SwiftLogNoOpLogHandler() }

    static func connect(
        _ config: DatabaseConfiguration, onClose: @escaping @Sendable () -> Void
    ) async throws -> Self {
        var tls = PostgresConnection.Configuration.TLS.disable
        if config.useTLS {
            // PostgresNIO supplies the DNS hostname for SNI, or validates the peer IP for literals.
            let settings = TLSConfiguration.makeClientConfiguration()
            do {
                tls = .require(try NIOSSLContext(configuration: settings))
            } catch {
                throw DatabaseError.tlsFailed
            }
        }
        var options = PostgresConnection.Configuration(
            host: config.host, port: config.port, username: config.username, password: config.password,
            database: config.database.isEmpty ? config.username : config.database, tls: tls
        )
        options.options.connectTimeout = .seconds(Int64(config.connectTimeout))
        do {
            let connection = try await PostgresConnection.connect(configuration: options, id: 0, logger: logger)
            connection.closeFuture.whenComplete { _ in onClose() }
            return Self(connection: connection)
        } catch let error as PSQLError {
            switch error.code {
            case .saslError, .authMechanismRequiresPassword, .unsupportedAuthMechanism:
                throw DatabaseError.authenticationFailed
            case .sslUnsupported, .failedToAddSSLHandler, .receivedUnencryptedDataAfterSSLRequest:
                throw DatabaseError.tlsFailed
            default:
                if error.serverInfo?[.sqlState]?.hasPrefix("28") == true {
                    throw DatabaseError.authenticationFailed
                }
                if error.underlying is NIOSSLError || error.underlying is NIOSSLExtraError {
                    throw DatabaseError.tlsFailed
                }
                throw DatabaseError.connectionFailed
            }
        }
    }

    var isActive: Bool { !connection.isClosed }

    func close() {
        // Keep the driver alive while the event loop closes its channel.
        connection.close().whenComplete { [connection] _ in withExtendedLifetime(connection) {} }
    }

    func query(_ sql: String, limit: Int) async throws -> DatabaseResult {
        let buffer = ResultBuffer(limit: limit)
        do {
            // The row callback gives us the command tag while draining the entire response, even
            // when the preview is full. The next statement can then use the same session.
            let metadata = try await connection.query(PostgresQuery(unsafeSQL: sql), logger: Self.logger) { row in
                guard !buffer.isFull else { return }
                if !buffer.hasColumns { buffer.setColumns(row.map(\.columnName)) }
                buffer.append(row.map(Self.display))
            }.get()
            return buffer.finish(affectedRows: metadata.command == "SELECT" ? nil : metadata.rows)
        } catch let error as PSQLError {
            // PSQLError itself can contain the full query, bindings and server diagnostics.
            if let info = error.serverInfo, let code = info[.sqlState], let message = info[.message] {
                throw DatabaseError.server(code: String(code.prefix(5)), message: String(message.prefix(1024)))
            }
            throw DatabaseError.connectionFailed
        }
    }

    private static func display(_ cell: PostgresCell) -> String? {
        guard let bytes = cell.bytes else { return nil }
        if cell.format == .text { return String(decoding: bytes.readableBytesView, as: UTF8.self) }
        // Extended queries return binary fields. Keep an unrecognised value distinguishable from NULL.
        do {
            switch cell.dataType {
            case .int2, .int4, .int8: return try cell.decode(Int64.self).description
            case .bool: return try cell.decode(Bool.self).description
            case .float4: return try cell.decode(Float.self).description
            case .float8: return try cell.decode(Double.self).description
            case .oid, .regproc, .regclass, .regtype:
                if let oid = bytes.getInteger(at: bytes.readerIndex, as: UInt32.self) { return String(oid) }
            case .uuid: return try cell.decode(UUID.self).uuidString.lowercased()
            case .text, .varchar, .bpchar, .name, .char, .json, .jsonb, .xml, .unknown, .void:
                return try cell.decode(String.self)
            case .numeric:
                if let value = numeric(bytes) { return value }
            case .date:
                if let days = bytes.getInteger(at: bytes.readerIndex, as: Int32.self) {
                    if days == .max { return "infinity" }
                    if days == .min { return "-infinity" }
                    return try cell.decode(Date.self).ISO8601Format(.iso8601.year().month().day())
                }
            case .timestamp, .timestamptz, .time:
                if let micros = bytes.getInteger(at: bytes.readerIndex, as: Int64.self) {
                    if micros == .max { return "infinity" }
                    if micros == .min { return "-infinity" }
                    if cell.dataType == .time, micros == 86_400_000_000 { return "24:00:00" }
                    let fraction = (micros % 1_000_000 + 1_000_000) % 1_000_000
                    let epoch = Date(timeIntervalSince1970: 946_684_800 + floor(Double(micros) / 1_000_000))
                    let value = cell.dataType == .time
                        ? epoch.ISO8601Format(.iso8601.time(includingFractionalSeconds: false))
                        : epoch.ISO8601Format(.iso8601.year().month().day().time(includingFractionalSeconds: false))
                    let suffix = fraction == 0 ? "" : String(format: ".%06lld", fraction)
                    return value + suffix + (cell.dataType == .timestamptz ? "Z" : "")
                }
            default:
                if cell.dataType.isUserDefined, !bytes.readableBytesView.contains(0),
                   let text = String(bytes: bytes.readableBytesView, encoding: .utf8) { return text }
            }
        } catch {
            // Fall back to bytes for invalid or unsupported binary representations.
        }
        return "0x" + bytes.hexDump(format: .compact(maxBytes: 8192))
    }

    // NUMERIC stores groups of four decimal digits. Converting through Double or Foundation.Decimal
    // would lose precision for large values and drop trailing fractional zeroes.
    private static func numeric(_ input: ByteBuffer) -> String? {
        var bytes = input
        guard let (count, weight, sign, scale) = bytes.readMultipleIntegers(as: (UInt16, Int16, UInt16, UInt16).self),
              bytes.readableBytes == Int(count) * 2 else { return nil }
        switch sign {
        case 0xc000: return "NaN"
        case 0xd000: return "Infinity"
        case 0xf000: return "-Infinity"
        case 0, 0x4000: break
        default: return nil
        }
        let integerGroups = max(1, Int(weight) + 1)
        let fractionalGroups = (Int(scale) + 3) / 4
        var digits = ""
        for index in -integerGroups..<fractionalGroups {
            let offset = index + Int(weight) + 1
            var value: UInt16 = 0
            if (0..<Int(count)).contains(offset) {
                guard let group = bytes.readInteger(as: UInt16.self), group < 10_000 else { return nil }
                value = group
            }
            let group = String(value)
            if index == 0 { digits.append(".") }
            if index != -integerGroups { digits += String(repeating: "0", count: 4 - group.count) }
            digits += group
        }
        digits.removeLast(4 * fractionalGroups - Int(scale))
        return sign == 0x4000 ? "-" + digits : digits
    }
}
