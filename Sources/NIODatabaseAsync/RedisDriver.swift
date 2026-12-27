import Foundation

final class RedisDriver: DatabaseDriver {
    private let transport: RedisTransport
    var isActive: Bool { transport.isActive }
    func close() { transport.close() }

    private init(_ transport: RedisTransport) { self.transport = transport }

    static func connect(_ config: DatabaseConfiguration,
                        onClose: @escaping @Sendable () -> Void) async throws -> RedisDriver {
        try Task.checkCancellation()
        let transport = try await RedisTransport.connect(config, onClose: onClose)
        do {
            let session = RedisDriver(transport)
            let username = config.username
            let password = config.password
            let standardUser = username.isEmpty || username == "default"
            if !standardUser || !password.isEmpty {
                let auth = standardUser ? ["AUTH", password] : ["AUTH", username, password]
                let reply = try await transport.request(auth.map { Data($0.utf8) })
                // Never echo a failed AUTH reply. Some servers include argument values.
                guard reply == .bytes(Data("OK".utf8)) else { throw DatabaseError.authenticationFailed }
            }
            if !config.database.isEmpty {
                let reply = try await session.execute([Data("SELECT".utf8), Data(config.database.utf8)])
                guard reply == .bytes(Data("OK".utf8)) else { throw DatabaseError.connectionFailed }
            }
            let reply = try await session.execute([Data("PING".utf8)])
            guard reply == .bytes(Data("PONG".utf8)) else { throw DatabaseError.connectionFailed }
            return session
        } catch {
            transport.close()
            throw error
        }
    }

    private func execute(_ arguments: [Data]) async throws -> RedisReply {
        let reply = try await transport.request(arguments)
        if case .error(let message) = reply {
            let parts = message.split(separator: " ", maxSplits: 1)
            let code = String(parts.first?.prefix(64) ?? "ERR")
            if code == "NOAUTH" || code == "WRONGPASS" { throw DatabaseError.authenticationFailed }
            throw DatabaseError.server(code: code, message: String(parts.dropFirst().first?.prefix(1024) ?? ""))
        }
        return reply
    }

    func query(_ sql: String, limit: Int) async throws -> DatabaseResult {
        let parsed = try RedisCommand(sql)
        guard parsed.supported else { throw DatabaseError.invalidQuery }
        let reply: RedisReply
        do {
            reply = try await execute(parsed.arguments)
        } catch DatabaseError.server where parsed.sensitive {
            // ACL and CONFIG errors may echo unredacted arguments.
            throw DatabaseError.server(code: "ERR", message: "Redis rejected a command containing sensitive arguments.")
        }
        if case .array(let items) = reply {
            let columns = parsed.name == "HGETALL" ? ["Field", "Value"] : ["Value"]
            return try Self.grid(items, columns: columns, limit: limit)
        }
        return try Self.grid([reply], columns: ["Value"], limit: limit)
    }

    /// MATCH is a Redis glob. SCAN may return an empty page before cursor 0.
    func scan(cursor: String, pattern: String?) async throws -> (cursor: String, keys: [Data]) {
        guard UInt64(cursor).map(String.init) == cursor, (pattern?.utf8.count ?? 0) <= 4096 else {
            throw DatabaseError.invalidQuery
        }
        var command = ["SCAN", cursor]
        if let pattern, !pattern.isEmpty { command += ["MATCH", pattern] }
        command += ["COUNT", "100"]
        let page = try await execute(command.map { Data($0.utf8) }).page()
        return (page.cursor, try page.values.map { value in
            guard case .bytes(let key) = value else { throw DatabaseError.connectionFailed }
            return key
        })
    }

    /// Send the original bytes as a single argument, including binary keys, quotes and newlines.
    func preview(key: Data) async throws -> DatabaseResult {
        func read(_ command: String, _ options: String...) async throws -> RedisReply {
            try await execute([Data(command.utf8), key] + options.map { Data($0.utf8) })
        }
        guard case .bytes(let raw) = try await read("TYPE"), let type = String(data: raw, encoding: .utf8),
              case .integer(let ttl) = try await read("TTL") else { throw DatabaseError.connectionFailed }
        let metadata = ["Type", "TTL (s)"]
        let prefix = [ttl == -2 ? "none" : type, String(ttl)]
        let summary = DatabaseResult(columns: metadata, rows: [prefix])
        guard ttl != -2 else { return summary }

        let columns: [String], items: [RedisReply]
        var more = false
        switch type {
        case "string":
            guard case .bytes(let bytes) = try await read("GETRANGE", "0", "65536") else { throw DatabaseError.connectionFailed }
            columns = ["Value"]
            more = bytes.count > 65536
            items = [.bytes(bytes.prefix(65536))]
        case "list":
            guard case .array(let values) = try await read("LRANGE", "0", "100") else { throw DatabaseError.connectionFailed }
            columns = ["Value"]
            items = values
        case "hash", "set":
            let page = try await read(type == "hash" ? "HSCAN" : "SSCAN", "0", "COUNT", "100").page()
            columns = type == "hash" ? ["Field", "Value"] : ["Member"]
            items = page.values
            more = page.cursor != "0"
        case "zset":
            guard case .array(let values) = try await read("ZRANGE", "0", "100", "WITHSCORES")
            else { throw DatabaseError.connectionFailed }
            columns = ["Member", "Score"]
            items = values
        case "stream":
            guard case .array(let entries) = try await read("XRANGE", "-", "+", "COUNT", "101")
            else { throw DatabaseError.connectionFailed }
            columns = ["ID", "Fields"]
            items = try entries.flatMap { entry -> [RedisReply] in
                guard case .array(let pair) = entry, pair.count == 2 else { throw DatabaseError.connectionFailed }
                return pair
            }
        default: return summary
        }
        if items.isEmpty {
            return DatabaseResult(columns: metadata, rows: [prefix], truncated: more)
        }
        let result = try Self.grid(items, columns: columns, limit: 100)
        return DatabaseResult(columns: metadata + columns, rows: result.rows.map { prefix + $0 },
                                   truncated: more || result.truncated)
    }

    private static func grid(_ items: [RedisReply], columns: [String], limit: Int) throws -> DatabaseResult {
        guard items.count.isMultiple(of: columns.count) else { throw DatabaseError.connectionFailed }
        let buffer = ResultBuffer(limit: limit)
        buffer.setColumns(columns)
        for index in stride(from: 0, to: items.count, by: columns.count) {
            if buffer.isFull { break }
            buffer.append(items[index..<(index + columns.count)].map(\.value))
        }
        return buffer.finish()
    }
}
