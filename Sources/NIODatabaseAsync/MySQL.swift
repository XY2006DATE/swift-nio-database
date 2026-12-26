import Foundation
import Logging
import MySQLNIO
import NIOCore
import NIOPosix
import NIOSSL

struct MySQLDriver: DatabaseDriver {
    private static let logger = Logger(label: "NIODatabaseAsync.MySQL") { _ in SwiftLogNoOpLogHandler() }
    private let connection: MySQLConnection
    var isActive: Bool { !connection.isClosed }

    static func connect(_ config: DatabaseConfiguration,
                        onClose: @escaping @Sendable () -> Void) async throws -> Self {
        do {
            let literal = try? SocketAddress(ipAddress: config.host, port: config.port)
            let address: SocketAddress
            if let literal {
                address = literal
            } else {
                // Keep blocking DNS resolution off Swift's cooperative executor.
                address = try await NIOThreadPool.singleton.runIfActive {
                    try SocketAddress.makeAddressResolvingHost(config.host, port: config.port)
                }
            }
            try Task.checkCancellation()
            let connection = try await MySQLConnection.connect(
                to: address, username: config.username, database: config.database,
                password: config.password, tlsConfiguration: config.useTLS ? .makeClientConfiguration() : nil,
                enforceTLS: config.useTLS, serverHostname: literal == nil ? config.host : nil,
                logger: logger, on: MultiThreadedEventLoopGroup.singleton.next()
            ).get()
            connection.channel.closeFuture.whenComplete { _ in onClose() }
            return Self(connection: connection)
        } catch MySQLError.secureConnectionRequired {
            throw DatabaseError.tlsFailed
        } catch MySQLError.server(let response) {
            switch response.errorCode.rawValue {
            case 1044, 1045, 1698: throw DatabaseError.authenticationFailed
            default: throw DatabaseError.server(code: String(response.errorCode.rawValue),
                                                message: String(response.errorMessage.prefix(1024)))
            }
        } catch is NIOSSLError {
            throw DatabaseError.tlsFailed
        } catch is NIOSSLExtraError {
            throw DatabaseError.tlsFailed
        } catch {
            throw DatabaseError.connectionFailed
        }
    }

    func close() {
        connection.close().whenComplete { [connection] _ in withExtendedLifetime(connection) {} }
    }

    func query(_ sql: String, limit: Int) async throws -> DatabaseResult {
        let command = TextQuery(sql: sql, limit: limit)
        do {
            try await connection.send(command, logger: Self.logger).get()
            return command.buffer.finish(affectedRows: command.affectedRows)
        } catch let error as DatabaseError {
            throw error
        } catch {
            // Do not reuse a session after a transport or packet decoding failure.
            close()
            throw DatabaseError.connectionFailed
        }
    }
}

// MySQLNIO's simpleQuery callback only exposes non-empty rows. Use the public
// command interface to keep column headers for zero-row queries and DML counts.
// MySQLNIO serializes these callbacks on the channel event loop.
private final class TextQuery: MySQLCommand, @unchecked Sendable {
    private enum Phase { case header, fields(Int), fieldTerminator, rows }
    private let sql: String
    private var phase = Phase.header
    private var names: [String] = []
    let buffer: ResultBuffer
    private(set) var affectedRows: Int?

    init(sql: String, limit: Int) {
        self.sql = sql
        self.buffer = ResultBuffer(limit: limit)
    }

    func activate(capabilities: MySQLProtocol.CapabilityFlags) throws -> MySQLCommandState {
        let query = MySQLProtocol.COM_QUERY(query: sql)
        return try MySQLCommandState(response: [.encode(query, capabilities: capabilities)])
    }

    func handle(packet: inout MySQLPacket, capabilities: MySQLProtocol.CapabilityFlags) throws -> MySQLCommandState {
        let flags = capabilities.intersection(.clientDefault)
        if packet.isError {
            let response = try packet.decode(MySQLProtocol.ERR_Packet.self, capabilities: flags)
            throw DatabaseError.server(code: String(response.errorCode.rawValue),
                                       message: String(response.errorMessage.prefix(1024)))
        }
        switch phase {
        case .header:
            if packet.isOK {
                let status = try packet.decode(MySQLProtocol.OK_Packet.self, capabilities: flags)
                affectedRows = Int(exactly: status.affectedRows)
                return MySQLCommandState(done: true)
            }
            let count = try packet.decode(MySQLProtocol.COM_QUERY_Response.self, capabilities: flags).columnCount
            guard (1...4096).contains(count) else { throw MySQLError.protocolError }
            phase = .fields(Int(count))
        case .fields(let count):
            let field = try packet.decode(MySQLProtocol.ColumnDefinition41.self, capabilities: flags)
            names.append(field.name)
            if names.count == count {
                buffer.setColumns(names)
                phase = flags.contains(.CLIENT_DEPRECATE_EOF) ? .rows : .fieldTerminator
            }
        case .fieldTerminator:
            guard packet.isEOF else { throw MySQLError.protocolError }
            phase = .rows
        case .rows:
            if packet.isEOF && packet.payload.readableBytes < 0xFF_FF_FF { return MySQLCommandState(done: true) }
            if !buffer.isFull {
                let row = try MySQLProtocol.TextResultSetRow.decode(from: &packet, columnCount: names.count)
                buffer.append(row.values.map { value in
                    guard let value else { return nil }
                    return String(bytes: value.readableBytesView, encoding: .utf8)
                        ?? "0x" + value.hexDump(format: .compact(maxBytes: 8192))
                })
            }
        }
        return MySQLCommandState()
    }
}
