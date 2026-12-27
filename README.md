# swift-nio-database

**简体中文** · [English](README.en.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Русский](README.ru.md) · [हिन्दी](README.hi.md)

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

`NIODatabaseAsync` 提供统一的 Swift 异步连接、执行和结果预览接口，支持 MySQL、MariaDB、PostgreSQL、Redis、ClickHouse、TiDB 和 CockroachDB。

## 通过 Swift Package Manager 安装

需要 Swift 6.2 或更高版本，支持 iOS 16+、macOS 13+ 和 visionOS 1+。

```swift
// 包依赖
.package(url: "https://github.com/XY2006DATE/swift-nio-database.git", from: "0.2.0")

// 目标依赖
.product(name: "NIODatabaseAsync", package: "swift-nio-database")
```

## 查询服务器版本

MySQL 和 MariaDB 使用 `.mysql`，默认端口为 3306。PostgreSQL 使用 `.postgresql`，默认端口为 5432，数据库名留空时使用用户名。`host` 只填主机名或不带方括号的 IP 地址，自定义端口通过 `port` 指定。默认启用 TLS 并验证服务器证书，验证失败时不会降级为明文连接。

若服务器使用私有 CA，请将单张 DER 编码的 CA 证书作为 `Data` 传入 `DatabaseConfiguration` 的 `tlsCACertificateDER` 参数。此连接将仅信任该证书，并继续校验服务器主机名或 IP 地址。省略该参数时使用系统信任设置。关闭 TLS 时传入证书或提供无效的 DER 数据会抛出 `DatabaseError.invalidConfiguration`。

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

## 选择引擎与浏览数据

- `.tidb` 使用 MySQL 协议，默认端口 4000。`.cockroachdb` 使用 PostgreSQL 协议，默认端口 26257，数据库名留空时连接 `defaultdb`。浏览 PostgreSQL 或 CockroachDB 的表前，先连接到对应数据库。
- `.clickhouse` 在 Apple 平台通过 HTTPS 8443 或 HTTP 8123 连接。请省略 SQL 的 `FORMAT` 子句。命名会话空闲 600 秒后需重新连接。预览达到行数或 8 MiB 上限时停止读取，服务器可能仍在运行查询。
- `.redis` 默认端口 6379，使用 RESP2。数据库编号可留空或填写非负整数，例如 `"2"`。使用 `query("PING")` 等命令，每次一条。认证与选库通过配置完成，不支持订阅等持续推送命令。响应帧上限为 8 MiB，超限时会断开连接。
- `DatabaseBrowseQuery` 按 SQL 方言生成只读目录和分页查询，每页 100 行并额外读取一行判断是否还有数据。Redis 通过 `SCAN` 返回原始键字节，游标为 `"0"` 时遍历结束。键预览包含类型、TTL 和最多 100 条记录或 64 KiB 字符串。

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

## 会话与结果预览

- `query` 直接执行 SQL，适合可信环境。不要拼接不可信输入。使用最小权限账号，将密码保存在仓库之外。服务器错误可能包含 SQL 片段，请勿直接写入日志。
- 每次执行一条语句，最多 4 MiB。同一会话并发查询会抛出 `DatabaseError.busy`。连接和查询默认分别在 20 秒和 60 秒后超时。取消正在执行的查询或查询超时都会关闭会话，需重新连接。客户端不会重试，写操作可能已生效。
- `limit` 默认为 500 行，可设为 1 到 10,000。保留的行数据预算为 8 MiB，超出行数或预算时 `truncated` 为 `true`。要减少服务器返回的数据，请在 SQL 中使用 `LIMIT`。
- `columns` 保留列顺序和重名列。`rows` 中的 `nil` 表示 SQL `NULL`，与空字符串有区别。无法解码的二进制值按十六进制预览，最多显示 8,192 字节。PostgreSQL 返回零行时没有列名，`timestamptz` 以 UTC 显示。

## 测试

直接运行 `swift test` 执行离线测试。

运行 `scripts/test-redis-integration.sh` 和 `scripts/test-clickhouse-integration.sh` 测试临时本机服务。需要 Python 3、OpenSSL 和支持 TLS 的 redis-server。设置 `CLICKHOUSE_BINARY` 可指定 ClickHouse 可执行文件。TiDB 和 CockroachDB 的只读测试数据要求见 [CompatibleSQLTests.swift](Tests/NIODatabaseAsyncTests/CompatibleSQLTests.swift)。

要运行集成测试，请在 `127.0.0.1` 准备可丢弃的实例，按需设置 `MYSQL_TEST_PORT`、`MARIADB_TEST_PORT` 或 `POSTGRES_TEST_PORT`，并设置 `DB_TEST_USERNAME`、`DB_TEST_PASSWORD` 和 `DB_TEST_DATABASE`，然后运行 `swift test`。测试实例需启用密码认证并允许创建临时表。常规测试使用本机明文连接，另有一项测试确认缺少适用于 `127.0.0.1` 的受信任证书时 TLS 连接会失败。

要额外测试私有 CA，可将对应的 `MYSQL_TEST_CA_DER`、`MARIADB_TEST_CA_DER` 或 `POSTGRES_TEST_CA_DER` 设为本地 DER 证书的文件路径。服务器证书须由该 CA 签发，并在 SAN 中包含 IP 地址 `127.0.0.1`。

## 许可证与依赖

[Apache 2.0](LICENSE.txt) · [Package.swift](Package.swift) · [SwiftNIO](https://github.com/apple/swift-nio) · [NIOSSL](https://github.com/apple/swift-nio-ssl) · [Swift Log](https://github.com/apple/swift-log) · [MySQLNIO](https://github.com/vapor/mysql-nio) · [PostgresNIO](https://github.com/vapor/postgres-nio)
