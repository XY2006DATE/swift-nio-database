# swift-nio-database

[简体中文](README.md) · **English** · [日本語](README.ja.md) · [한국어](README.ko.md) · [Русский](README.ru.md) · [हिन्दी](README.hi.md)

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

`NIODatabaseAsync` provides a single async Swift API for MySQL, MariaDB and PostgreSQL using [MySQLNIO](https://github.com/vapor/mysql-nio) and [PostgresNIO](https://github.com/vapor/postgres-nio). Each `DatabaseClient` keeps one authenticated session so transactions and temporary tables persist across queries.

## Install with Swift Package Manager

Requires Swift 6.2 or later. Supports iOS 16+, macOS 13+ and visionOS 1+.

```swift
// Package dependencies
.package(url: "https://github.com/XY2006DATE/swift-nio-database.git", from: "0.1.1")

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

    let result = try await client.query("SELECT version() AS server_version", limit: 1)
    return result.rows.first?.first ?? nil
}
```

## Sessions and result previews

- `query` runs raw SQL in a trusted environment. Never interpolate untrusted input. Use a least-privilege account and keep credentials out of source control. Avoid logging server errors, which may include SQL fragments.
- Run one statement at a time, up to 4 MiB. Overlapping queries on one session throw `DatabaseError.busy`. Connection and query timeouts default to 20 and 60 seconds. Canceling a running query or reaching its timeout closes the session. Reconnect before the next query. The client never retries. Writes may already have taken effect.
- `limit` defaults to 500 rows and accepts 1 to 10,000. Retained row data has an 8 MiB budget. Exceeding either limit sets `truncated` to `true`. The client still drains the response. Use SQL `LIMIT` to reduce the rows sent by the server.
- `columns` preserves order and duplicate names. In `rows`, `nil` represents SQL `NULL`, distinct from an empty string. Binary values that require a hex preview show up to 8,192 bytes. For PostgreSQL, the client has no column names for empty results and displays `timestamptz` in UTC.

## Tests

Run `swift test` for offline tests.

For integration tests, use disposable instances on `127.0.0.1`. Set `MYSQL_TEST_PORT`, `MARIADB_TEST_PORT` or `POSTGRES_TEST_PORT` for each engine to test. Set `DB_TEST_USERNAME`, `DB_TEST_PASSWORD` and `DB_TEST_DATABASE`, then run `swift test`. Enable password authentication and grant permission to create temporary tables. Most checks use local plaintext connections. A separate check expects TLS to fail without a trusted certificate for `127.0.0.1`.

To also test a private CA, point `MYSQL_TEST_CA_DER`, `MARIADB_TEST_CA_DER` or `POSTGRES_TEST_CA_DER` to its local DER file. The server certificate must be signed by that CA and include `127.0.0.1` as an IP subject alternative name.

## License and dependencies

[Apache 2.0](LICENSE.txt) · [Package.swift](Package.swift) · [SwiftNIO](https://github.com/apple/swift-nio) · [NIOSSL](https://github.com/apple/swift-nio-ssl) · [Swift Log](https://github.com/apple/swift-log)
