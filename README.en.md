# swift-nio-database

[简体中文](README.md) · **English** · [日本語](README.ja.md) · [한국어](README.ko.md) · [Русский](README.ru.md) · [हिन्दी](README.hi.md)

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

`NIODatabaseAsync` provides one asynchronous Swift API for connections, queries and previews across MySQL, MariaDB, PostgreSQL, Redis, ClickHouse, TiDB and CockroachDB.

## Install with Swift Package Manager

Requires Swift 6.2 or later. Supports iOS 16+, macOS 13+ and visionOS 1+.

```swift
// Package dependencies
.package(url: "https://github.com/XY2006DATE/swift-nio-database.git", from: "0.2.0")

// Target dependencies
.product(name: "NIODatabaseAsync", package: "swift-nio-database")
```

## Read the server version

Choose `.mysql` for MySQL or MariaDB (port 3306) and `.postgresql` for PostgreSQL (port 5432). PostgreSQL uses the username as the database name if left blank. Pass a hostname or unbracketed IP address as `host` and override `port` separately. TLS verifies the server certificate by default. Verification failures end the connection attempt.

For a private CA, pass a single DER-encoded CA certificate as `Data` in `DatabaseConfiguration`’s `tlsCACertificateDER` parameter. The connection trusts only this anchor and still checks the server hostname or IP address. Omit it to use system trust. Invalid DER or supplying a certificate with TLS disabled throws `DatabaseError.invalidConfiguration`.

```swift
import NIODatabaseAsync

func serverVersion(engine: DatabaseEngine, host: String, database: String,
                   username: String, password: String) async throws -> String? {
    let config = try DatabaseConfiguration(
        engine: engine, host: host, username: username,
        password: password, database: database
    )
    let client = try await DatabaseClient.connect(config)
    defer { client.close() }

    let statement = engine == .redis ? "INFO server" : "SELECT version() AS server_version"
    let result = try await client.query(statement, limit: 1)
    if engine == .redis {
        let info = result.rows.first?.first ?? nil
        return info?.split(whereSeparator: { $0.isNewline })
            .first(where: { $0.hasPrefix("redis_version:") })
            .map { String($0.dropFirst("redis_version:".count)) }
    }
    return result.rows.first?.first ?? nil
}
```

## Engines and data browsing

- `.tidb` uses the MySQL protocol on port 4000. `.cockroachdb` uses the PostgreSQL protocol on 26257 and defaults to `defaultdb`. Connect to the desired database before listing tables on PostgreSQL or CockroachDB.
- `.clickhouse` uses HTTPS on 8443 or HTTP on 8123 on Apple platforms. Omit the SQL `FORMAT` clause. Reconnect after a named session has been idle for 600 seconds. Reading stops at the row limit or 8 MiB. The server may continue executing the query.
- `.redis` uses RESP2 on 6379. Leave the database blank or pass a nonnegative index such as `"2"`. Send one command per call, e.g. `query("PING")`. Configure authentication and database selection at login. Streaming commands such as subscriptions are unsupported. Reply frames over 8 MiB close the connection.
- `DatabaseBrowseQuery` generates read-only SQL for catalogs and 100-row pages plus one lookahead row. Redis `SCAN` returns raw key bytes. Continue until the cursor is `"0"`. A preview includes type, TTL and up to 100 entries or 64 KiB of a string.

```swift
func listTables(_ client: DatabaseClient, engine: DatabaseEngine, database: String) async throws -> DatabaseResult {
    let request = DatabaseBrowseQuery.tables(database: database)
    return try await client.query(request.sql(for: engine))
}

func previewFirstKey(_ redis: DatabaseClient) async throws -> DatabaseResult? {
    var cursor = "0"
    repeat {
        let page = try await redis.scanRedisKeys(cursor: cursor, pattern: "user:*")
        if let key = page.keys.first { return try await redis.previewRedisKey(key) }
        cursor = page.cursor
    } while cursor != "0"
    return nil
}
```

## Sessions and result previews

- `query` runs raw SQL in a trusted environment. Never interpolate untrusted input. Use a least-privilege account and keep credentials out of source control. Avoid logging server errors, which may include SQL fragments.
- Run one statement at a time, up to 4 MiB. Overlapping queries on one session throw `DatabaseError.busy`. Connection and query timeouts default to 20 and 60 seconds. Canceling a running query or reaching its timeout closes the session. Reconnect before the next query. The client never retries. Writes may already have taken effect.
- `limit` defaults to 500 rows and accepts 1 to 10,000. Retained row data has an 8 MiB budget. Exceeding either limit sets `truncated` to `true`. Use SQL `LIMIT` to reduce the rows sent by the server.
- `columns` preserves order and duplicate names. In `rows`, `nil` represents SQL `NULL`, distinct from an empty string. Binary values that require a hex preview show up to 8,192 bytes. For PostgreSQL, the client has no column names for empty results and displays `timestamptz` in UTC.

## Tests

Run `swift test` for offline tests.

Run `scripts/test-redis-integration.sh` and `scripts/test-clickhouse-integration.sh` with Python 3, OpenSSL and a TLS-enabled redis-server. Set `CLICKHOUSE_BINARY` to include a real local ClickHouse server. See [CompatibleSQLTests.swift](Tests/NIODatabaseAsyncTests/CompatibleSQLTests.swift) for the read-only TiDB and CockroachDB fixtures.

For integration tests, use disposable instances on `127.0.0.1`. Set `MYSQL_TEST_PORT`, `MARIADB_TEST_PORT` or `POSTGRES_TEST_PORT` for each engine to test. Set `DB_TEST_USERNAME`, `DB_TEST_PASSWORD` and `DB_TEST_DATABASE`, then run `swift test`. Enable password authentication and grant permission to create temporary tables. Most checks use local plaintext connections. A separate check expects TLS to fail without a trusted certificate for `127.0.0.1`.

To also test a private CA, point `MYSQL_TEST_CA_DER`, `MARIADB_TEST_CA_DER` or `POSTGRES_TEST_CA_DER` to its local DER file. The server certificate must be signed by that CA and include `127.0.0.1` as an IP subject alternative name.

## License and dependencies

[Apache 2.0](LICENSE.txt) · [Package.swift](Package.swift) · [SwiftNIO](https://github.com/apple/swift-nio) · [NIOSSL](https://github.com/apple/swift-nio-ssl) · [Swift Log](https://github.com/apple/swift-log) · [MySQLNIO](https://github.com/vapor/mysql-nio) · [PostgresNIO](https://github.com/vapor/postgres-nio)
