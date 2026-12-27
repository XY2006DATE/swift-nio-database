import Foundation
import XCTest
@testable import NIODatabaseAsync

final class ClickHouseTests: XCTestCase, @unchecked Sendable {
    func testResults() throws {
        let input = "x\tx\tx\ty\tz\nNullable(String)\tString\tString\tInt256\tString\n"
            + "\\N\t\\\\N\t\t18446744073709551615\t前\\t中\\n后\\'\n"
        let result = try ClickHouseResponse.decode(Array(input.utf8), limit: 1)
        XCTAssertEqual(result.columns, ["x", "x", "x", "y", "z"])
        XCTAssertEqual(result.rows, [[nil, "\\N", "", "18446744073709551615", "前\t中\n后'"]])
        XCTAssertFalse(result.truncated)
        let partial = try ClickHouseResponse.decode(Array((input + "partial").utf8), limit: 2, truncated: true)
        XCTAssertTrue(partial.truncated)
        XCTAssertEqual(partial.rows, result.rows)
        let capped = try ClickHouseResponse.decode(Array("n\nUInt32\n1\n2\n3\n".utf8), limit: 2)
        XCTAssertEqual(capped.rows, [["1"], ["2"]])
        XCTAssertTrue(capped.truncated)
        for invalid in ["<html>\n", "n\nUInt32\n1\t2\n", "n\nUInt32\n1", "n\tm\nUInt32\n1\n"] {
            XCTAssertThrowsError(try ClickHouseResponse.decode(Array(invalid.utf8), limit: 1))
        }
    }

    #if canImport(Security) && canImport(os)
    private func connect(_ port: Int, host: String = "127.0.0.1", database: String = "",
                         user: String = "test", password: String? = nil,
                         tls: Bool = false, ca: Data? = nil) async throws -> DatabaseClient {
        let secret = try XCTUnwrap(password ?? ProcessInfo.processInfo.environment["CLICKHOUSE_TEST_PASSWORD"])
        let config = try DatabaseConfiguration(engine: .clickhouse, host: host, port: port, username: user,
                                               password: secret, database: database, useTLS: tls,
                                               connectTimeout: 5, tlsCACertificateDER: ca)
        return try await DatabaseClient.connect(config)
    }

    func testTransport() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["CLICKHOUSE_TEST_TLS_PORT"].flatMap(Int.init), let path = env["CLICKHOUSE_TEST_CA"] else {
            throw XCTSkip("No local ClickHouse HTTPS fixture configured")
        }
        let ca = try Data(contentsOf: URL(fileURLWithPath: path))
        for (hostname, anchor) in [("localhost", nil), ("127.0.0.1", Optional(ca))] {
            do {
                _ = try await connect(port, host: hostname, tls: true, ca: anchor)
                XCTFail("Accepted wrong hostname or untrusted root")
            } catch DatabaseError.tlsFailed {}
        }
        let client = try await connect(port, host: "localhost", tls: true, ca: ca)
        defer { client.close() }
        do {
            _ = try await client.query("REDIRECT")
            XCTFail("Allowed a redirect")
        } catch DatabaseError.server(let code, _) {
            XCTAssertEqual(code, "HTTP 307")
        }
        do {
            _ = try await client.query("EXPIRED")
            XCTFail("Reused an expired session")
        } catch DatabaseError.closed {}
        XCTAssertFalse(client.isActive)
    }

    func testServer() async throws {
        guard let port = ProcessInfo.processInfo.environment["CLICKHOUSE_TEST_PORT"].flatMap(Int.init) else {
            throw XCTSkip("No local ClickHouse server configured")
        }
        do {
            _ = try await connect(port, password: "invalid")
            XCTFail("Accepted a bad password")
        } catch DatabaseError.authenticationFailed {}
        let client = try await connect(port, database: "system")
        defer { client.close() }
        let db = try await client.query("SELECT currentDatabase()")
        XCTAssertEqual(db.rows, [["system"]])
        let value = try await client.query(#"""
            SELECT toDecimal128('18446744073709551615.123456789', 9), NULL, '', '\\N', '值\t\n', [1,2]
            """#)
        XCTAssertEqual(value.rows, [["18446744073709551615.123456789", nil, "", "\\N", "值\t\n", "[1,2]"]])
        let large = try await client.query("SELECT number FROM numbers(10000)", limit: 17)
        XCTAssertEqual(large.rows.count, 17)
        XCTAssertTrue(large.truncated)
        let wide = try await client.query("SELECT repeat('0123456789', 900000)")
        XCTAssertTrue(wide.rows.isEmpty && wide.truncated)
        do {
            _ = try await client.query("SELECT unknownColumn")
            XCTFail("Accepted a server exception")
        } catch DatabaseError.server(let code, let text) {
            XCTAssertEqual(code, "47")
            XCTAssertTrue(text.contains("unknownColumn"))
        }
        let databases = try await client.query(DatabaseBrowseQuery.databases.sql(for: .clickhouse))
        XCTAssertTrue(databases.rows.contains(["system"]))
        let tables = try await client.query(DatabaseBrowseQuery.tables(database: "system").sql(for: .clickhouse))
        XCTAssertTrue(tables.rows.contains(where: { $0.first == "system" && $0[1] == "databases" }))
        let rows = try await client.query(DatabaseBrowseQuery.rows(schema: "system", table: "databases")
            .sql(for: .clickhouse))
        XCTAssertTrue(rows.columns.contains("name") && !rows.rows.isEmpty)

        let other = try await connect(port, user: "", password: "")
        defer { other.close() }
        _ = try await other.query("CREATE TEMPORARY TABLE ec_ch (id UInt64)")
        let insert = try await other.query("INSERT INTO ec_ch VALUES (123)")
        XCTAssertEqual(insert.affectedRows, 1)
        let temporary = try await other.query("SELECT * FROM ec_ch")
        XCTAssertEqual(temporary.rows, [["123"]])
        let running = Task { try await other.query("SELECT sleep(2)") }
        try await Task.sleep(for: .milliseconds(100))
        running.cancel()
        do {
            _ = try await running.value
            XCTFail("Cancelled SQL completed")
        } catch is CancellationError {}
        XCTAssertFalse(other.isActive)
    }
    #endif
}
