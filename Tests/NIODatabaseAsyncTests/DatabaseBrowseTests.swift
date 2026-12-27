import Foundation
import NIODatabaseAsync
import XCTest

final class DatabaseBrowseTests: XCTestCase {
    func testEngineDefaults() throws {
        let ports: [DatabaseEngine: Int] = [
            .mysql: 3306, .postgresql: 5432, .redis: 6379, .clickhouse: 8443, .tidb: 4000, .cockroachdb: 26257
        ]
        for engine in DatabaseEngine.allCases {
            XCTAssertEqual(engine.defaultPort, ports[engine])
            let plain = try DatabaseConfiguration(engine: engine, host: "localhost", username: "reader",
                                                  password: "", useTLS: false)
            XCTAssertEqual(plain.port, engine == .clickhouse ? 8123 : engine.defaultPort)
            XCTAssertEqual(plain.database, engine == .cockroachdb ? "defaultdb" : "")
        }
        for engine in [DatabaseEngine.clickhouse, .redis] {
            let config = try DatabaseConfiguration(engine: engine, host: "::1", username: "", password: "")
            XCTAssertEqual(config.username, "default")
        }
        for invalid in ["-1", "01", "1.0", "prod", "2147483648", "１２"] {
            XCTAssertThrowsError(try DatabaseConfiguration(engine: .redis, host: "localhost", username: "",
                                                           password: "", database: invalid))
        }
        XCTAssertThrowsError(try DatabaseConfiguration(engine: .clickhouse, host: "db", username: "user:name", password: ""))
    }

    func testCatalogDialectsAndPaging() throws {
        typealias Query = DatabaseBrowseQuery
        for engine in DatabaseEngine.allCases {
            let listing = Query.tables(database: "db")
            let rows = Query.rows(schema: "s", table: "t")
            let keys = Query.primaryKey(schema: "s", table: "t")
            let columns = Query.columns(schema: "s", table: "t")
            if engine == .redis {
                for query in [Query.databases, listing, rows, keys, columns] {
                    XCTAssertThrowsError(try query.sql(for: engine))
                }
                continue
            }
            for query in [Query.databases, listing, rows] {
                XCTAssertThrowsError(try query.sql(for: engine, offset: -1))
                let sql = try query.sql(for: engine, offset: 100)
                XCTAssertTrue(sql.hasSuffix(" LIMIT 101 OFFSET 100"))
                XCTAssertFalse(sql.contains(";"))
            }
            let sql = try listing.sql(for: engine)
            XCTAssertTrue(sql.contains("6462"))
            switch engine {
            case .clickhouse:
                XCTAssertTrue(sql.contains("FROM system.tables") && sql.contains("unhex("))
                XCTAssertThrowsError(try keys.sql(for: engine))
            case .cockroachdb:
                XCTAssertTrue(sql.contains("has_schema_privilege") && sql.contains("has_table_privilege"))
            case .tidb:
                XCTAssertTrue(sql.contains("GROUP BY") && sql.contains("PRIVILEGES"))
                XCTAssertTrue(try Query.databases.sql(for: engine).contains("UNION"))
            default: break
            }
            if engine.supportsCellEditing {
                XCTAssertTrue(try columns.sql(for: engine).contains("AS is_updatable"))
            } else {
                XCTAssertThrowsError(try columns.sql(for: engine))
            }
        }
    }

    func testIdentifiers() throws {
        typealias Query = DatabaseBrowseQuery
        let name = "a\\`\u{301}\"' ;--表"
        for engine in DatabaseEngine.allCases where engine != .redis {
            let catalog = try Query.tables(database: name).sql(for: engine)
            XCTAssertFalse(catalog.contains(name))
            XCTAssertFalse(catalog.contains(";"))
            let quoted = try Query.quotedIdentifier(name, for: engine)
            if engine == .clickhouse {
                XCTAssertEqual(quoted, "`a\\\\\\`\u{301}\"' ;--表`")
            } else if engine.usesMySQLProtocol {
                XCTAssertEqual(quoted, "`a\\``\u{301}\"' ;--表`")
            } else {
                XCTAssertEqual(quoted, "\"a\\`\u{301}\"\"' ;--表\"")
            }
            let query = Query.rows(schema: name, table: name)
            XCTAssertEqual(try query.sql(for: engine, orderBy: [name]),
                           "SELECT * FROM \(quoted).\(quoted) ORDER BY \(quoted) LIMIT 101 OFFSET 0")
            for invalid in ["", "a\0b"] {
                XCTAssertThrowsError(try Query.tables(database: invalid).sql(for: engine))
                XCTAssertThrowsError(try query.sql(for: engine, orderBy: [invalid]))
            }
        }
    }
}
