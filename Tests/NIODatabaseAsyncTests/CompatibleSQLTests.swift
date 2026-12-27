import Foundation
import XCTest
import NIODatabaseAsync

/// Read-only integration tests for disposable loopback instances. Set TIDB_TEST_PORT
/// or COCKROACHDB_TEST_PORT to opt in. The fixtures use passwordless root and reader
/// accounts, with TLS disabled. The tests never create users, grant access or write data.
///
/// In TiDB's test database or CockroachDB's defaultdb.public schema, prepare:
/// - records(id INT PRIMARY KEY, description VARCHAR(100)) with (1, '测试'), (2, NULL).
/// - paged(id INT PRIMARY KEY, name VARCHAR(20)) with IDs 1 through 220.
/// - write_only(id INT PRIMARY KEY) and a view summary over records.
/// Give reader SELECT on records and INSERT on write_only, with no database-wide
/// table grants. For CockroachDB grant CONNECT on defaultdb and SELECT on a table
/// named "spaced !"."curious.name" (empty) without granting USAGE on that schema.
final class CompatibleSQLTests: XCTestCase, @unchecked Sendable {
    func testConnectionAndBrowserDefaults() throws {
        for (engine, port) in [(DatabaseEngine.tidb, 4000), (.cockroachdb, 26257)] {
            let config = try DatabaseConfiguration(engine: engine, host: "localhost", username: "reader", password: "")
            XCTAssertEqual(config.port, port)
            XCTAssertEqual(config.database, engine == .tidb ? "" : "defaultdb")
            XCTAssertTrue(config.useTLS)
            let metadata = DatabaseBrowseQuery.columns(schema: "test", table: "records")
            XCTAssertThrowsError(try metadata.sql(for: engine))
        }
    }

    func testTiDB() async throws {
        try await check(.tidb, portVariable: "TIDB_TEST_PORT", database: "test", schema: "test")
    }

    func testCockroachDB() async throws {
        try await check(.cockroachdb, portVariable: "COCKROACHDB_TEST_PORT", database: "defaultdb", schema: "public")
    }

    private func check(_ engine: DatabaseEngine, portVariable: String, database: String, schema: String) async throws {
        guard let raw = ProcessInfo.processInfo.environment[portVariable] else {
            throw XCTSkip("Set \(portVariable) to run the local \(engine) fixture")
        }
        let port = try XCTUnwrap(Int(raw))
        for user in ["root", "reader"] {
            let config = try DatabaseConfiguration(engine: engine, host: "127.0.0.1", port: port,
                username: user, password: "", useTLS: false, connectTimeout: 5)
            let client = try await DatabaseClient.connect(config)
            defer { client.close() }
            let current = try await client.query(engine == .tidb ? "SELECT DATABASE()" : "SELECT current_database()")
            XCTAssertEqual(current.rows, [[engine == .tidb ? nil : database]])

            func browse(_ query: DatabaseBrowseQuery, offset: Int = 0, keys: [String] = []) async throws -> DatabaseResult {
                let sql = try query.sql(for: engine, offset: offset, orderBy: keys)
                let result = try await client.query(sql)
                XCTAssertFalse(result.truncated)
                return result
            }

            let databases = try await browse(.databases)
            XCTAssertTrue(databases.rows.contains([database]), "Include databases visible through table grants")
            let tables = try await browse(.tables(database: database))
            if user == "reader" {
                XCTAssertEqual(tables.rows, [[schema, "records", "BASE TABLE"]])
            } else {
                for name in ["records", "paged", "write_only"] {
                    XCTAssertTrue(tables.rows.contains([schema, name, "BASE TABLE"]), "Missing table \(name)")
                }
                XCTAssertTrue(tables.rows.contains([schema, "summary", "VIEW"]))
                if engine == .cockroachdb {
                    XCTAssertTrue(tables.rows.contains(["spaced !", "curious.name", "BASE TABLE"]))
                    let quoted = try await browse(.rows(schema: "spaced !", table: "curious.name"))
                    XCTAssertTrue(quoted.rows.isEmpty)
                }
            }

            let primaryKey = try await browse(.primaryKey(schema: schema, table: "records"))
            XCTAssertEqual(primaryKey.rows, [["id"]])
            let records = try await browse(.rows(schema: schema, table: "records"), keys: ["id"])
            XCTAssertEqual(records.columns, ["id", "description"])
            XCTAssertEqual(records.rows, [["1", "测试"], ["2", nil]])

            guard user == "root" else { continue }
            let keys = try await browse(.primaryKey(schema: schema, table: "paged"))
            let order = keys.rows.compactMap { $0.first ?? nil }
            XCTAssertEqual(order, ["id"])
            var ids: [String] = []
            let size = DatabaseBrowseQuery.pageSize
            for offset in stride(from: 0, to: 220, by: size) {
                let page = try await browse(.rows(schema: schema, table: "paged"), offset: offset, keys: order)
                // The extra row signals another page. It must appear again at the next offset.
                XCTAssertEqual(page.rows.count, min(220 - offset, size + 1))
                ids += page.rows.prefix(size).compactMap { $0.first ?? nil }
            }
            XCTAssertEqual(ids, (1...220).map(String.init))
        }
    }
}
