import Foundation
import XCTest
@testable import NIODatabaseAsync

final class RedisTests: XCTestCase, @unchecked Sendable {
    // Await a command before passing its result to XCTest's synchronous autoclosure.
    private func check(_ condition: Bool, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(condition, file: file, line: line)
    }

    func testCommandSyntaxAndHistory() throws {
        let command = try RedisCommand(#"SET 'a b' "\x00\xff\n""#)
        check(command.arguments == [Data("SET".utf8), Data("a b".utf8), Data([0, 255, 10])])
        check(RedisCommand.encode([Data(), Data([10])]) == Data("*2\r\n$0\r\n\r\n$1\r\n\n\r\n".utf8))
        for bad in ["", "GET 'x", "GET a\nDEL b", "PING \"a\"b", #"GET "\xQ""#] {
            check((try? RedisCommand(bad)) == nil)
        }
        for unsupported in ["SELECT 2", "hello 3", "MONITOR", "PSUBSCRIBE *", "CLIENT REPLY OFF", "SCRIPT DEBUG yes"] {
            check(try !RedisCommand(unsupported).supported)
        }
        for sensitive in [" 'aUth' secret", "HELLO 2 AUTH name secret", "acl SETUSER name >secret",
                          "CONFIG SET requirepass secret", "GET a\nAUTH secret", #" "\x41UTH" secret"#] {
            check(!RedisCommandPreview.historyLine(sensitive).contains("secret"))
        }
        check(RedisCommandPreview.historyLine("GET a") == "GET a")
        XCTAssertEqual(RedisCommandPreview.display(Data([0, 255])), "base64:AP8=")
    }

    func testIncrementalRESP() throws {
        let reply = Data("*4\r\n$-1\r\n:2\r\n*2\r\n-ERR wrong\r\n$2\r\n\r\n\r\n*0\r\n".utf8)
        var decoder = RedisDecoder()
        for byte in reply.dropLast() {
            check(try decoder.append(Data([byte])) == nil)
        }
        check(try decoder.append(Data([reply.last!])) ==
              .array([.null, .integer(2), .array([.error("ERR wrong"), .bytes(Data([13, 10]))]), .array([])]))
        for malformed in ["$-2\r\n", "$9223372036854775807\r\n", "*65537\r\n",
                          String(repeating: "*1\r\n", count: 33), "+OK\r\n+EXTRA\r\n", "$1\r\nabc"] {
            var invalid = RedisDecoder()
            do {
                _ = try invalid.append(Data(malformed.utf8))
                XCTFail("Accepted invalid frame")
            } catch is DatabaseError {}
        }
    }

    /// Run with scripts/test-redis-integration.sh. The fixture creates its own disposable
    /// loopback instance so that the ACL and data changes cannot affect a normal server.
    func testLocalServer() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let raw = env["REDIS_FIXTURE_PORT"] else { throw XCTSkip("No local Redis fixture configured") }
        let port = try XCTUnwrap(Int(raw))
        let tlsPort = try XCTUnwrap(env["REDIS_FIXTURE_TLS_PORT"].flatMap(Int.init))
        let caPath = try XCTUnwrap(env["REDIS_FIXTURE_CA_DER"])
        let ca = try Data(contentsOf: URL(fileURLWithPath: caPath))
        func open(_ db: String = "", tls: Bool = false, trusted: Bool = true, host: String = "127.0.0.1",
                  username: String = "default", password: String = "") async throws -> DatabaseClient {
            let config = try DatabaseConfiguration(engine: .redis, host: host, port: tls ? tlsPort : port,
                                                   username: username, password: password, database: db,
                                                   useTLS: tls, connectTimeout: 5,
                                                   tlsCACertificateDER: tls && trusted ? ca : nil)
            return try await DatabaseClient.connect(config)
        }

        let local = try await open()
        defer { local.close() }
        let owner = try XCTUnwrap(env["REDIS_FIXTURE_PID"])
        let server = try await local.query("INFO SERVER")
        let info = try XCTUnwrap(server.rows.first?.first ?? nil)
        guard info.contains("process_id:\(owner)\r\n") else {
            return XCTFail("Refusing to write to an unexpected Redis instance")
        }
        check(try await local.query("PING").rows == [["PONG"]])
        for (trusted, host) in [(false, "localhost"), (true, "127.0.0.1")] {
            do {
                _ = try await open("1", tls: true, trusted: trusted, host: host)
                XCTFail("Accepted invalid TLS trust")
            } catch DatabaseError.tlsFailed {}
        }
        _ = try await local.query("ACL SETUSER ec on >testpass ~* +@all")
        do {
            _ = try await local.query("ACL SETUSER ec invalid-option")
            XCTFail("Expected a redacted error")
        } catch DatabaseError.server(_, let message) {
            XCTAssertFalse(message.contains("invalid-option"))
        }
        do {
            _ = try await open(username: "ec", password: "wrong")
            XCTFail("Accepted invalid password")
        } catch DatabaseError.authenticationFailed {}
        let client = try await open("2", tls: true, host: "localhost", username: "ec", password: "testpass")
        defer { client.close() }
        check(try await client.query("ACL WHOAMI").rows == [["ec"]])
        _ = try await client.query(#"SET "a b" "汉字\r\n" EX 60"#)
        check(try await local.query("GET 'a b'").rows == [[nil]])
        check(try await client.query("MGET 'a b' missing").rows == [["汉字\r\n"], [nil]])
        _ = try await client.query(#"SET "\xFF\x00" "\xFF""#)
        do {
            _ = try await client.scanRedisKeys(cursor: "0 MATCH *")
            XCTFail("Accepted an invalid cursor")
        } catch DatabaseError.invalidQuery {}
        let page = try await client.scanRedisKeys(cursor: "0", pattern: "a*")
        check(page.keys == [Data("a b".utf8)])
        check(try await client.scanRedisKeys(cursor: "0", pattern: nil).keys.contains(Data([255, 0])))
        check(try await client.previewRedisKey(Data([255, 0])).rows == [["string", "-1", "base64:/w=="]])
        check(try await client.previewRedisKey(Data("missing".utf8)).rows == [["none", "-2"]])
        _ = try await client.query("HSET h field value")
        _ = try await client.query("RPUSH l a b")
        _ = try await client.query("SADD s a")
        _ = try await client.query("ZADD z 1 a")
        _ = try await client.query("XADD x 1-0 a b")
        check(try await client.previewRedisKey(Data("h".utf8)).rows == [["hash", "-1", "field", "value"]])
        check(try await client.previewRedisKey(Data("l".utf8)).rows.count == 2)
        check(try await client.previewRedisKey(Data("s".utf8)).rows == [["set", "-1", "a"]])
        check(try await client.previewRedisKey(Data("z".utf8)).rows == [["zset", "-1", "a", "1"]])
        check(try await client.previewRedisKey(Data("x".utf8)).rows == [["stream", "-1", "1-0", #"["a", "b"]"#]])
        _ = try await client.query("SET big " + String(repeating: "x", count: 70_000))
        check(try await client.previewRedisKey(Data("big".utf8)).truncated)
        let many = try await client.query("MGET missing missing missing", limit: 2)
        check(many.rows.count == 2 && many.truncated)
        do {
            _ = try await client.query("GET h")
            XCTFail("Expected a Redis error")
        } catch DatabaseError.server(let code, _) { XCTAssertEqual(code, "WRONGTYPE") }
        check(try await client.query("PING").rows == [["PONG"]])

        do {
            _ = try await client.query("SELECT 0")
            XCTFail("Changed the selected database")
        } catch DatabaseError.invalidQuery {}
        let waiting = Task { try await client.query("BLPOP waiting 0") }
        try await Task.sleep(for: .milliseconds(100))
        do {
            _ = try await client.query("PING")
            XCTFail("Overlapping commands")
        } catch DatabaseError.busy {}
        waiting.cancel()
        do {
            _ = try await waiting.value
            XCTFail("Cancellation failed")
        } catch is CancellationError {}
        check(!client.isActive)

        let timed = try await open()
        do {
            _ = try await timed.query("BLPOP waiting 0", timeout: 1)
            XCTFail("Expected timeout")
        } catch DatabaseError.timeout {}
        check(!timed.isActive)
        _ = try await local.query("ACL SETUSER default >testpass")
        let legacy = try await open(password: "testpass")
        check(try await legacy.query("PING").rows == [["PONG"]])
        let identity = try await legacy.query("CLIENT ID")
        let id = try XCTUnwrap(identity.rows.first?.first ?? nil)
        _ = try await local.query("CLIENT KILL ID \(id)")
        for _ in 0..<100 where legacy.isActive { try await Task.sleep(for: .milliseconds(10)) }
        check(!legacy.isActive)
    }
}
