import Foundation
import XCTest
@testable import NIODatabaseAsync

final class DatabaseTests: XCTestCase, @unchecked Sendable {
    func testConfiguration() throws {
        for engine in [DatabaseEngine.mysql, .postgresql] {
            let config = try DatabaseConfiguration(engine: engine, host: "::1", username: "reader", password: "secret")
            XCTAssertTrue(config.useTLS)
            XCTAssertEqual(config.port, engine == .mysql ? 3306 : 5432)
            XCTAssertFalse(String(reflecting: config).contains("secret"))
            for host in ["", "my host", "user:secret@host", "host/path", "host\0"] {
                XCTAssertThrowsError(try DatabaseConfiguration(engine: engine, host: host, username: "db", password: ""))
            }
            XCTAssertThrowsError(try DatabaseConfiguration(engine: engine, host: "db", port: 65536, username: "db", password: ""))
            XCTAssertThrowsError(try DatabaseConfiguration(engine: engine, host: "db", username: " ", password: ""))
        }
    }

    func testTLSConfiguration() throws {
        for engine in [DatabaseEngine.mysql, .postgresql] {
            func settings(tls: Bool = true, ca: Data? = nil) throws -> DatabaseConfiguration {
                try DatabaseConfiguration(engine: engine, host: "localhost", username: "reader", password: "",
                                          useTLS: tls, tlsCACertificateDER: ca)
            }
            let defaults = try XCTUnwrap(settings().tlsConfiguration)
            XCTAssertEqual(defaults.certificateVerification, .fullVerification)
            XCTAssertEqual(defaults.trustRoots, .default)
            XCTAssertNil(try settings(tls: false).tlsConfiguration)
            for malformed in [Data(), Data([0x30, 0x00]), Data("invalid".utf8)] {
                XCTAssertThrowsError(try settings(ca: malformed)) { error in
                    XCTAssertEqual(error as? DatabaseError, .invalidConfiguration)
                }
            }
        }
    }

    func testLimitAndNull() {
        let buffer = ResultBuffer(limit: 1)
        buffer.setColumns(["value", "value"])
        buffer.append([nil, ""])
        XCTAssertFalse(buffer.finish().truncated)
        buffer.append(["2", "3"])
        XCTAssertTrue(buffer.finish().truncated)
        XCTAssertEqual(buffer.finish().rows, [[nil, ""]])
        XCTAssertEqual(buffer.finish().columns, ["value", "value"])
    }

    func testResultBudget() {
        let buffer = ResultBuffer(limit: 5)
        buffer.append([String(repeating: "a", count: 8 * 1024 * 1024)])
        XCTAssertTrue(buffer.isFull)
        XCTAssertTrue(buffer.finish().rows.isEmpty)
    }

    func testMySQL() async throws { try await checkLocalServer("MYSQL") }
    func testMariaDB() async throws { try await checkLocalServer("MARIADB") }
    func testPostgreSQL() async throws { try await checkLocalServer("POSTGRES") }

    private func checkLocalServer(_ name: String) async throws {
        let env = ProcessInfo.processInfo.environment
        guard let raw = env[name + "_TEST_PORT"] else { throw XCTSkip("No local \(name) instance configured") }
        let engine: DatabaseEngine = name == "POSTGRES" ? .postgresql : .mysql
        let port = try XCTUnwrap(Int(raw))
        let username = try XCTUnwrap(env["DB_TEST_USERNAME"])
        let password = try XCTUnwrap(env["DB_TEST_PASSWORD"])
        let db = try XCTUnwrap(env["DB_TEST_DATABASE"])
        func settings(password: String, tls: Bool = false, database: String, ca: Data? = nil) throws -> DatabaseConfiguration {
            try DatabaseConfiguration(engine: engine, host: "127.0.0.1", port: port, username: username,
                                      password: password, database: database, useTLS: tls, connectTimeout: 5,
                                      tlsCACertificateDER: ca)
        }
        let config = try settings(password: password, database: db)
        let client = try await DatabaseClient.connect(config)
        defer { client.close() }
        XCTAssertTrue(client.isActive)
        let text = try await client.query("SELECT '数据库 🐬' AS x, NULL AS x, '' AS blank")
        XCTAssertEqual(text.columns, ["x", "x", "blank"])
        XCTAssertEqual(text.rows, [["数据库 🐬", nil, ""]])
        let catalog = try await client.query("""
            SELECT table_schema, table_name FROM information_schema.tables
            WHERE table_schema = 'information_schema' AND LOWER(table_name) = 'tables'
            """)
        let names = try XCTUnwrap(catalog.rows.first)
        XCTAssertEqual(names.map { $0?.lowercased() }, ["information_schema", "tables"])
        _ = try await client.query("CREATE TEMPORARY TABLE ec_test_values (id INT)")
        let change = try await client.query("INSERT INTO ec_test_values VALUES (1), (2), (3)")
        XCTAssertEqual(change.affectedRows, 3)
        let preview = try await client.query("SELECT id FROM ec_test_values ORDER BY id", limit: 2)
        XCTAssertEqual(preview.rows, [["1"], ["2"]])
        XCTAssertTrue(preview.truncated)
        let empty = try await client.query("SELECT id FROM ec_test_values WHERE 1=0")
        XCTAssertTrue(empty.rows.isEmpty)
        if engine == .mysql {
            XCTAssertEqual(empty.columns, ["id"])
            let unscoped = try await DatabaseClient.connect(settings(password: password, database: ""))
            defer { unscoped.close() }
            let database = try await unscoped.query("SELECT DATABASE()")
            XCTAssertEqual(database.rows, [[nil]])
        } else {
            let types = try await client.query("""
                SELECT '0.0000123'::numeric, '-1234567890123456789.1200'::numeric, true,
                    '2025-01-01'::date, '2000-01-01 12:00:00.000001'::timestamp,
                    '{"x":1}'::jsonb, decode('00ff','hex')
                """)
            XCTAssertEqual(types.rows, [["0.0000123", "-1234567890123456789.1200", "true", "2025-01-01",
                                         "2000-01-01T12:00:00.000001", "{\"x\": 1}", "0x00ff"]])
        }
        do {
            _ = try await client.query("SELECT * FROM")
            XCTFail("Expected SQL error")
        } catch DatabaseError.server(let code, _) {
            XCTAssertFalse(code.isEmpty)
        }
        let afterError = try await client.query("SELECT COUNT(*) FROM ec_test_values")
        XCTAssertEqual(afterError.rows, [["3"]])
        do {
            let other = try await DatabaseClient.connect(settings(password: password + "x", database: db))
            other.close()
            XCTFail("Incorrect password accepted")
        } catch DatabaseError.authenticationFailed {}
        // The disposable instance has no trusted TLS certificate for 127.0.0.1.
        do {
            let other = try await DatabaseClient.connect(settings(password: password, tls: true, database: db))
            other.close()
            XCTFail("TLS must not downgrade or trust a self-signed server")
        } catch DatabaseError.tlsFailed {}
        if let path = env[name + "_TEST_CA_DER"] {
            let ca = try Data(contentsOf: URL(fileURLWithPath: path))
            XCTAssertThrowsError(try settings(password: password, database: db, ca: ca))
            XCTAssertThrowsError(try settings(password: password, tls: true, database: db, ca: ca + ca))
            let secure = try settings(password: password, tls: true, database: db, ca: ca)
            let tls = try XCTUnwrap(secure.tlsConfiguration)
            XCTAssertEqual(tls.certificateVerification, .fullVerification)
            XCTAssertTrue(tls.additionalTrustRoots.isEmpty)
            guard case .certificates(let roots) = tls.trustRoots else { return XCTFail("Expected custom CA") }
            XCTAssertEqual(roots.count, 1)
            XCTAssertEqual(try roots.first?.toDERBytes(), Array(ca))
            let verified = try await DatabaseClient.connect(secure)
            defer { verified.close() }
            let result = try await verified.query("SELECT 1")
            XCTAssertEqual(result.rows, [["1"]])
        }
        let waitSQL = engine == .mysql ? "SELECT SLEEP(5)" : "SELECT pg_sleep(5)"
        let running = Task { try await client.query(waitSQL) }
        try await Task.sleep(for: .milliseconds(150))
        do {
            _ = try await client.query("SELECT 2")
            XCTFail("Concurrent query accepted")
        } catch DatabaseError.busy {}
        running.cancel()
        do {
            _ = try await running.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertFalse(client.isActive)
        let timed = try await DatabaseClient.connect(config)
        defer { timed.close() }
        do {
            _ = try await timed.query(waitSQL, timeout: 1)
            XCTFail("Expected timeout")
        } catch DatabaseError.timeout {}
        XCTAssertFalse(timed.isActive)
    }
}
