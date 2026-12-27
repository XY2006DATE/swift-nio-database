import Foundation

/// Display helpers for Redis terminals. History masking targets known credential
/// commands. Values in arbitrary data commands may still contain sensitive data.
public enum RedisCommandPreview {
    public static func historyLine(_ command: String) -> String {
        guard let parsed = try? RedisCommand(command) else { return "…" }
        return parsed.sensitive ? parsed.name + " …" : command
    }

    /// Preserve binary values with Base64 when UTF-8 text would lose information.
    public static func display(_ bytes: Data) -> String {
        if !bytes.contains(0), let text = String(data: bytes, encoding: .utf8) { return text }
        return "base64:" + bytes.base64EncodedString()
    }
}

/// Split one redis-cli style command. Keep arguments binary-safe through RESP framing.
struct RedisCommand {
    let arguments: [Data]
    let name: String
    let subcommand: String

    init(_ input: String) throws {
        guard input.utf8.count <= 4 * 1024 * 1024 else { throw DatabaseError.invalidQuery }
        let bytes = Array(input.utf8)
        var offset = 0
        var arguments = [Data]()
        func space(_ byte: UInt8) -> Bool { byte == 32 || (9...13).contains(byte) }
        while offset < bytes.count {
            var newline = false
            while offset < bytes.count, space(bytes[offset]) {
                if bytes[offset] == 10 || bytes[offset] == 13 { newline = true }
                offset += 1
            }
            if offset == bytes.count { break }
            guard (!newline || arguments.isEmpty), arguments.count < 16_384 else { throw DatabaseError.invalidQuery }
            var argument = [UInt8]()
            var quote: UInt8?
            while offset < bytes.count {
                var byte = bytes[offset]
                if quote == nil, space(byte) { break }
                offset += 1
                if byte == quote {
                    guard offset == bytes.count || space(bytes[offset]) else { throw DatabaseError.invalidQuery }
                    quote = nil
                    break
                }
                if quote == nil, byte == 34 || byte == 39 {
                    quote = byte
                    continue
                }
                if byte == 92, offset < bytes.count {
                    if quote == 34 {
                        byte = bytes[offset]
                        offset += 1
                        switch byte {
                        case 110: byte = 10 // \n
                        case 114: byte = 13 // \r
                        case 116: byte = 9  // \t
                        case 98: byte = 8   // \b
                        case 97: byte = 7   // \a
                        case 120: // \xNN
                            guard offset + 2 <= bytes.count, bytes[offset] != 43, bytes[offset] != 45,
                                  let value = UInt8(String(decoding: bytes[offset..<(offset + 2)], as: UTF8.self), radix: 16)
                            else { throw DatabaseError.invalidQuery }
                            byte = value
                            offset += 2
                        default: break
                        }
                    } else if quote == 39, bytes[offset] == 39 {
                        byte = 39
                        offset += 1
                    }
                }
                argument.append(byte)
            }
            guard quote == nil else { throw DatabaseError.invalidQuery }
            arguments.append(Data(argument))
        }
        guard let first = arguments.first, !first.isEmpty,
              first.allSatisfy({ (33...126).contains($0) }) else { throw DatabaseError.invalidQuery }
        self.arguments = arguments
        name = String(decoding: first, as: UTF8.self).uppercased()
        subcommand = String(decoding: arguments.dropFirst().first?.prefix(64) ?? Data(), as: UTF8.self)
            .prefix(while: { $0 != "\0" }).uppercased()
    }

    // These commands can change the identity, protocol version, or the invariant
    // of exactly one reply per submitted command on this authenticated connection.
    var supported: Bool {
        switch name {
        case "AUTH", "HELLO", "RESET", "SELECT", "QUIT", "SUBSCRIBE", "PSUBSCRIBE", "SSUBSCRIBE",
             "UNSUBSCRIBE", "PUNSUBSCRIBE", "SUNSUBSCRIBE", "MONITOR", "SYNC", "PSYNC", "REPLCONF":
            return false
        case "CLIENT": return !["REPLY", "TRACKING", "CACHING"].contains(subcommand)
        case "SCRIPT": return subcommand != "DEBUG"
        default: return true
        }
    }

    var sensitive: Bool {
        switch name {
        case "AUTH", "HELLO", "MIGRATE", "SENTINEL", "MODULE": true
        case "ACL": subcommand == "SETUSER"
        case "CONFIG": subcommand == "SET"
        default: false
        }
    }

    static func encode(_ arguments: [Data]) -> Data {
        var request = Data("*\(arguments.count)\r\n".utf8)
        for argument in arguments {
            request.append(contentsOf: "$\(argument.count)\r\n".utf8)
            request.append(argument)
            request.append(contentsOf: [13, 10])
        }
        return request
    }
}

enum RedisReply: Sendable, Equatable {
    case bytes(Data), integer(Int64), error(String), array([RedisReply]), null

    var value: String? {
        switch self {
        case .null: return nil
        case .integer(let value): return String(value)
        case .bytes(let bytes): return RedisCommandPreview.display(bytes)
        case .error(let error): return "(error) " + error
        case .array:
            var output = ""
            writeNested(to: &output, encoder: JSONEncoder())
            return output
        }
    }

    // Quote nested values so e.g. [null, "null", 123, "123"] stay distinct.
    private func writeNested(to output: inout String, encoder: JSONEncoder) {
        switch self {
        case .null: output += "null"
        case .integer(let value): output += String(value)
        case .array(let members):
            output += "["
            for (index, member) in members.enumerated() {
                if index > 0 { output += ", " }
                member.writeNested(to: &output, encoder: encoder)
            }
            output += "]"
        case .bytes, .error:
            guard let data = try? encoder.encode(value) else { output += "null"; return }
            output += String(decoding: data, as: UTF8.self)
        }
    }

    func page() throws -> (cursor: String, values: [RedisReply]) {
        guard case .array(let page) = self, page.count == 2,
              case .bytes(let bytes) = page[0], let cursor = String(data: bytes, encoding: .utf8),
              UInt64(cursor).map(String.init) == cursor, case .array(let values) = page[1]
        else { throw DatabaseError.connectionFailed }
        return (cursor, values)
    }
}

/// Incremental RESP2 parser. A bulk payload can contain arbitrary CRLF sequences.
/// Retain a single bounded frame and continue from the last parsed offset.
struct RedisDecoder {
    private static let tooLarge = DatabaseError.server(
        code: "REDIS_LIMIT", message: "Reply too large. Use a smaller range or SCAN."
    )
    private static let limit = 8 * 1024 * 1024
    private var bytes = [UInt8]()
    private var start = 0
    private var end = 1
    private var stack: [(count: Int, items: [RedisReply])] = []
    private var slots = 65_536

    mutating func append(_ data: some Collection<UInt8>) throws -> RedisReply? {
        guard data.count <= Self.limit - bytes.count else { throw Self.tooLarge }
        bytes.append(contentsOf: data)
        while start < bytes.count {
            while end < bytes.count, bytes[end] != 13 {
                guard end - start < 65_536 else { throw Self.tooLarge }
                end += 1
            }
            guard end + 1 < bytes.count else { return nil }
            guard bytes[end + 1] == 10 else { throw DatabaseError.connectionFailed }
            let header = bytes[(start + 1)..<end]
            let tag = bytes[start]
            var next = end + 2
            var reply: RedisReply
            switch tag {
            case 43: reply = .bytes(Data(header)) // +
            case 45: reply = .error(String(decoding: header, as: UTF8.self)) // -
            case 58: // :
                guard let number = Int64(String(decoding: header, as: UTF8.self)) else { throw DatabaseError.connectionFailed }
                reply = .integer(number)
            case 36, 42: // $ or *
                guard header.count <= 20, let size = Int(String(decoding: header, as: UTF8.self)),
                      size >= -1 else { throw DatabaseError.connectionFailed }
                if size == -1 {
                    reply = .null
                } else if tag == 36 {
                    guard size <= Self.limit - next - 2 else { throw Self.tooLarge }
                    guard next + size + 2 <= bytes.count else { return nil }
                    guard bytes[next + size] == 13, bytes[next + size + 1] == 10 else { throw DatabaseError.connectionFailed }
                    reply = .bytes(Data(bytes[next..<(next + size)]))
                    next += size + 2
                } else if size > 0 {
                    guard size <= slots, stack.count < 32 else { throw Self.tooLarge }
                    slots -= size
                    stack.append((size, []))
                    start = next
                    end = next + 1
                    continue
                } else {
                    reply = .array([])
                }
            default: throw DatabaseError.connectionFailed
            }
            start = next
            end = next + 1
            while let index = stack.indices.last {
                stack[index].items.append(reply)
                guard stack[index].items.count == stack[index].count else { break }
                reply = .array(stack.removeLast().items)
            }
            if stack.isEmpty {
                guard start == bytes.count else { throw DatabaseError.connectionFailed }
                return reply
            }
        }
        return nil
    }
}
